import Testing
@testable import Ghostty

struct TerminalSurfaceCloseRouteTests {
    @Test func immediateCloseOfFinalTerminalClosesTabWithoutConfirmation() {
        let route = TerminalSurfaceCloseRoute.resolve(
            isRoot: true,
            hasMultipleTabs: true,
            withConfirmation: false
        )

        #expect(route == .tabImmediately)
    }

    @Test func immediateCloseOfOnlyTerminalClosesWindowWithoutConfirmation() {
        let route = TerminalSurfaceCloseRoute.resolve(
            isRoot: true,
            hasMultipleTabs: false,
            withConfirmation: false
        )

        #expect(route == .windowImmediately)
    }

    @Test func normalRootCloseKeepsConfirmationRoutes() {
        #expect(
            TerminalSurfaceCloseRoute.resolve(
                isRoot: true,
                hasMultipleTabs: true,
                withConfirmation: true
            ) == .tab
        )
        #expect(
            TerminalSurfaceCloseRoute.resolve(
                isRoot: true,
                hasMultipleTabs: false,
                withConfirmation: true
            ) == .window
        )
    }

    @Test func splitClosePreservesRequestedConfirmationBehavior() {
        #expect(
            TerminalSurfaceCloseRoute.resolve(
                isRoot: false,
                hasMultipleTabs: true,
                withConfirmation: false
            ) == .split(withConfirmation: false)
        )
        #expect(
            TerminalSurfaceCloseRoute.resolve(
                isRoot: false,
                hasMultipleTabs: true,
                withConfirmation: true
            ) == .split(withConfirmation: true)
        )
    }
}
