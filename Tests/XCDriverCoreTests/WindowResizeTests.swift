import Testing
import UICore

@testable import XCDriverCore

private let requested = Size(width: 1000, height: 600)

@Test func acceptsAWindowWithinTheToleranceOfTheRequestedSize() throws {
    let edge = WindowResize.toleranceInPoints
    try WindowResize.checkReached(requested, requested: requested)
    try WindowResize.checkReached(Size(width: 1000 - edge, height: 600 + edge), requested: requested)
    #expect(WindowResize.isReached(Size(width: 1000 + edge, height: 600 - edge), requested: requested))
}

@Test func rejectsAWindowOutsideTheToleranceInWidthOrHeight() {
    let edge = WindowResize.toleranceInPoints
    #expect(!WindowResize.isReached(Size(width: 1000 + edge + 1, height: 600), requested: requested))
    #expect(!WindowResize.isReached(Size(width: 1000, height: 600 - edge - 1), requested: requested))
}

@Test func namesTheReachedAndTheRequestedSizeWithoutMacuiAdvice() {
    let error = #expect(throws: MacUIError.self) {
        try WindowResize.checkReached(Size(width: 1440.4, height: 900), requested: Size(width: 1900, height: 1000))
    }

    #expect(
        error
            == .invalidInput(
                "The window reached 1440x900, not the requested 1900x1000; the screen edge or the app's size limits stop it"))
    #expect(error?.exitCode == 65)
}

private let screen = Frame(x: 0, y: 0, width: 1920, height: 1080)
private let windowSize = Size(width: 900, height: 600)

@Test func endsTheDragAtTheRequestedSizeWhenItFitsOnTheScreen() {
    let end = WindowResize.dragEnd(
        corner: Point(x: 1000, y: 700), window: windowSize, requested: Size(width: 700, height: 450), screen: screen)

    #expect(end == Point(x: 800, y: 550))
}

@Test func holdsTheDragEndInsideTheScreenWhenTheRequestedSizeIsBeyondIt() {
    let end = WindowResize.dragEnd(
        corner: Point(x: 1000, y: 700), window: windowSize, requested: Size(width: 3000, height: 2000), screen: screen)

    #expect(end == Point(x: 1919, y: 1079))
}

@Test func holdsTheDragEndInsideAScreenThatDoesNotStartAtTheOrigin() {
    let offsetScreen = Frame(x: 100, y: 50, width: 800, height: 600)
    let end = WindowResize.dragEnd(
        corner: Point(x: 300, y: 300), window: windowSize, requested: Size(width: 10, height: 10), screen: offsetScreen)

    #expect(end == Point(x: 100, y: 50))
}

@Test func keepsTheSlowestVelocityForShortDrags() {
    #expect(WindowResize.dragVelocityInPointsPerSecond(distance: 200) == WindowResize.slowestDragPointsPerSecond)
}

@Test func speedsUpLongDragsToFitTheLongestDrag() {
    let distance = 3000.0

    let velocity = WindowResize.dragVelocityInPointsPerSecond(distance: distance)

    #expect(distance / velocity <= WindowResize.longestDragSeconds)
}

@Test func countsADragAsProgressOnlyWhenWidthOrHeightChangedBeyondTheTolerance() {
    let edge = WindowResize.toleranceInPoints
    #expect(WindowResize.madeProgress(from: windowSize, to: Size(width: 900 + edge + 1, height: 600)))
    #expect(WindowResize.madeProgress(from: windowSize, to: Size(width: 900, height: 600 - edge - 1)))
    #expect(!WindowResize.madeProgress(from: windowSize, to: Size(width: 900 + edge, height: 600 - edge)))
}
