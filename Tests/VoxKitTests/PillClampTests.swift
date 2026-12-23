import CoreGraphics
import XCTest
@testable import VoxKit

/// The owner's bug: hovering a pill near an edge pushed it off the screen.
/// Every size the pill takes (idle, hover, recording; horizontal and
/// vertical) must stay inside its own display's usable area, from every
/// edge and corner, on every display.
final class PillClampTests: XCTestCase {
    /// A 14" MacBook Pro: notched, menu bar 37 pt, Dock 70 pt.
    private let builtIn = CGRect(x: 0, y: 0, width: 1512, height: 982)
    private var builtInVisible: CGRect { CGRect(x: 0, y: 70, width: 1512, height: 982 - 70 - 37) }
    /// A second display to the left and above (negative origin).
    private let external = CGRect(x: -2560, y: 300, width: 2560, height: 1440)
    private var externalVisible: CGRect { CGRect(x: -2560, y: 300, width: 2560, height: 1440 - 25) }

    private let sizes: [(String, CGSize)] = [
        ("idle", CGSize(width: 68, height: 14)), ("hover", CGSize(width: 120, height: 32)),
        ("recording", CGSize(width: 280, height: 44)), ("idle vertical", CGSize(width: 14, height: 68)),
        ("hover vertical", CGSize(width: 32, height: 120)), ("recording vertical", CGSize(width: 44, height: 219)),
    ]
    private let spots: [(String, Double, Double)] = [
        ("bottom-left", 0, 0), ("bottom", 0.5, 0), ("bottom-right", 1, 0),
        ("left", 0, 0.5), ("centre", 0.5, 0.5), ("right", 1, 0.5),
        ("top-left", 0, 1), ("top", 0.5, 1), ("top-right", 1, 1),
    ]

    private func assertEverySizeStaysInside(_ area: CGRect, _ display: String, file: StaticString = #filePath, line: UInt = #line) {
        for (spot, x, y) in spots {
            for (startName, start) in sizes {
                let resting = PillPlacement.Position(x: x, y: y).frame(size: start, in: area)
                XCTAssertTrue(area.contains(resting), "\(display) \(spot) \(startName) placed outside", file: file, line: line)
                for (name, size) in sizes {
                    let grown = PillPlacement.resize(resting, to: size, in: area)
                    XCTAssertTrue(area.contains(grown), "\(display) \(spot): \(startName) → \(name) \(grown) leaves \(area)", file: file, line: line)
                    XCTAssertEqual(grown.size, size, "\(display) \(spot): never shrunk to fit", file: file, line: line)
                    // And back again, still inside, the edge side unchanged.
                    let back = PillPlacement.resize(grown, to: start, in: area)
                    XCTAssertTrue(area.contains(back), "\(display) \(spot): back to \(startName) leaves", file: file, line: line)
                }
            }
        }
    }

    func testEveryEdgeAndCornerOfTheBuiltInDisplay() {
        assertEverySizeStaysInside(builtInVisible, "built-in")
    }

    func testEveryEdgeAndCornerOfASecondDisplayWithANegativeOrigin() {
        assertEverySizeStaysInside(externalVisible, "external")
    }

    func testCornersGrowInward() {
        let area = builtInVisible
        let topRight = PillPlacement.Position(x: 1, y: 1).frame(size: CGSize(width: 14, height: 68), in: area)
        let hovered = PillPlacement.resize(topRight, to: CGSize(width: 32, height: 120), in: area)
        XCTAssertEqual(hovered.maxX, topRight.maxX, "a right-edge pill grows left")
        XCTAssertEqual(hovered.maxY, topRight.maxY, "a top-edge pill grows down")
        let bottomLeft = PillPlacement.Position(x: 0, y: 0).frame(size: CGSize(width: 68, height: 14), in: area)
        let recording = PillPlacement.resize(bottomLeft, to: CGSize(width: 280, height: 44), in: area)
        XCTAssertEqual(recording.minX, bottomLeft.minX, "a left-edge pill grows right")
        XCTAssertEqual(recording.minY, bottomLeft.minY, "a bottom-edge pill grows up")
    }

    func testAPillAlreadyPastTheEdgeIsPulledBackIn() {
        // What AppKit's own resize from the bottom-left corner left behind.
        let off = CGRect(x: builtInVisible.maxX - 6, y: 400, width: 32, height: 120)
        let fixed = PillPlacement.resize(off, to: off.size, in: builtInVisible)
        XCTAssertTrue(builtInVisible.contains(fixed))
    }

    func testTheNotchAndAHiddenMenuBar() {
        // Menu bar shown: the visible frame already stops below it.
        XCTAssertEqual(PillPlacement.usableArea(visible: builtInVisible, screen: builtIn, safeAreaTop: 32), builtInVisible)
        // Menu bar set to hide: the visible frame reaches the top, the
        // notch's safe area doesn't.
        let hiddenBar = CGRect(x: 0, y: 70, width: 1512, height: 982 - 70)
        let usable = PillPlacement.usableArea(visible: hiddenBar, screen: builtIn, safeAreaTop: 32)
        XCTAssertEqual(usable.maxY, 982 - 32)
        let top = PillPlacement.Position(x: 0.5, y: 1).frame(size: CGSize(width: 120, height: 32), in: usable)
        XCTAssertLessThanOrEqual(top.maxY, 982 - 32, "never under the camera housing")
        // No notch: unchanged.
        XCTAssertEqual(PillPlacement.usableArea(visible: hiddenBar, screen: builtIn, safeAreaTop: 0), hiddenBar)
    }

    func testThePillsOwnDisplayIsTheOneClampedTo() {
        let displays = [builtIn, external]
        XCTAssertEqual(PillPlacement.displayIndex(for: CGRect(x: -100, y: 900, width: 32, height: 120), in: displays), 1)
        XCTAssertEqual(PillPlacement.displayIndex(for: CGRect(x: 1400, y: 500, width: 32, height: 120), in: displays), 0)
        // Straddling the seam: the one holding the centre.
        XCTAssertEqual(PillPlacement.displayIndex(for: CGRect(x: -10, y: 500, width: 30, height: 20), in: displays), 0)
        XCTAssertEqual(PillPlacement.displayIndex(for: CGRect(x: -40, y: 500, width: 60, height: 20), in: displays), 1)
        // Off every display (a display was unplugged): the nearest.
        XCTAssertEqual(PillPlacement.displayIndex(for: CGRect(x: 3000, y: 100, width: 20, height: 20), in: displays), 0)
        XCTAssertEqual(PillPlacement.displayIndex(for: CGRect(x: -4000, y: 1000, width: 20, height: 20), in: displays), 1)
        XCTAssertNil(PillPlacement.displayIndex(for: .zero, in: []))
    }

    func testTheBubbleStaysOnScreenFromEveryEdgeAndCorner() {
        for area in [builtInVisible, externalVisible] {
            for (spot, x, y) in spots {
                let pill = PillPlacement.Position(x: x, y: y).frame(size: CGSize(width: 120, height: 32), in: area)
                let edge = PillPlacement.nearestEdge(of: pill, in: area)
                for size in [CGSize(width: 120, height: 40), CGSize(width: 360, height: 90), CGSize(width: 260, height: 140)] {
                    let bubble = BubblePlacement.frame(size: size, pill: pill, edge: edge, in: area)
                    XCTAssertTrue(area.contains(bubble), "\(spot): bubble \(bubble) leaves \(area)")
                }
            }
        }
    }
}

/// The bubble's text is capped in height and scrolls past it.
final class BubbleScrollTests: XCTestCase {
    private let visible = CGRect(x: 0, y: 70, width: 1512, height: 875)
    private let line: CGFloat = 16
    private let chrome: CGFloat = 20

    func testShortTextIsItsOwnHeightAndDoesNotScroll() {
        let pill = CGRect(x: 700, y: 76, width: 120, height: 32)
        let viewport = BubblePlacement.textViewport(contentHeight: 32, lineHeight: line, chrome: chrome, pill: pill, edge: .bottom, in: visible)
        XCTAssertEqual(viewport.height, 32)
        XCTAssertFalse(viewport.scrolls)
    }

    func testLongTextIsCappedAtTheEdgesLineCountAndScrolls() {
        let bottom = CGRect(x: 700, y: 76, width: 120, height: 32)
        let horizontal = BubblePlacement.textViewport(contentHeight: 400, lineHeight: line, chrome: chrome, pill: bottom, edge: .bottom, in: visible)
        XCTAssertEqual(horizontal.height, line * CGFloat(BubblePlacement.maxLines(for: .bottom)))
        XCTAssertTrue(horizontal.scrolls)

        let side = CGRect(x: 6, y: 400, width: 32, height: 120)
        let vertical = BubblePlacement.textViewport(contentHeight: 400, lineHeight: line, chrome: chrome, pill: side, edge: .left, in: visible)
        XCTAssertEqual(vertical.height, line * CGFloat(BubblePlacement.maxLines(for: .left)))
        XCTAssertTrue(vertical.scrolls)
    }

    func testTheCapNeverExceedsTheRoomOnTheScreen() {
        // A short display: the bubble's text area shrinks to the room left
        // beside the pill, and the whole bubble still fits on screen.
        let short = CGRect(x: 0, y: 0, width: 800, height: 120)
        let pill = CGRect(x: 340, y: 6, width: 120, height: 32)
        let viewport = BubblePlacement.textViewport(contentHeight: 400, lineHeight: line, chrome: chrome, pill: pill, edge: .bottom, in: short)
        XCTAssertTrue(viewport.scrolls)
        let card = BubblePlacement.frame(size: CGSize(width: 360, height: viewport.height + chrome), pill: pill, edge: .bottom, in: short)
        XCTAssertTrue(short.insetBy(dx: BubblePlacement.inset, dy: BubblePlacement.inset).contains(card), "\(card)")
        XCTAssertGreaterThanOrEqual(card.minY, pill.maxY, "still beside the pill, not over it")
        XCTAssertGreaterThanOrEqual(viewport.height, line, "always at least one line")
    }

    func testFollowsNewTextUntilScrolledUpAndResumesAtTheBottom() {
        var follow = BubbleScrollFollow()
        let viewport: CGFloat = 48
        XCTAssertTrue(follow.isFollowing)
        // Following: text grows, Vox scrolls to the end.
        follow.scrolled(offset: 0, contentHeight: 48, viewportHeight: viewport)
        follow.scrolled(offset: 0, contentHeight: 96, viewportHeight: viewport)
        XCTAssertTrue(follow.isFollowing, "growing text under a still scroll isn't the user scrolling away")
        follow.scrolled(offset: 48, contentHeight: 96, viewportHeight: viewport)
        XCTAssertTrue(follow.isFollowing)
        // The user scrolls up: paused, even as more text arrives.
        follow.scrolled(offset: 20, contentHeight: 96, viewportHeight: viewport)
        XCTAssertFalse(follow.isFollowing)
        follow.scrolled(offset: 20, contentHeight: 144, viewportHeight: viewport)
        XCTAssertFalse(follow.isFollowing)
        // Back near the bottom (within the tolerance): following again.
        follow.scrolled(offset: 144 - 48 - 4, contentHeight: 144, viewportHeight: viewport)
        XCTAssertTrue(follow.isFollowing)
        // A new bubble starts following.
        follow.scrolled(offset: 0, contentHeight: 144, viewportHeight: viewport)
        XCTAssertFalse(follow.isFollowing)
        follow.reset()
        XCTAssertTrue(follow.isFollowing)
    }
}
