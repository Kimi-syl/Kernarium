// SPDX-License-Identifier: GPL-2.0-or-later

import Testing
@testable import Kernarium

struct JitBootMenuTests {
    private func shouldPrepare(
        debuggerAttached: Bool = true,
        alreadyPrepared: Bool = false,
        preparing: Bool = false,
        attemptedThisAttach: Bool = false,
        guestRunning: Bool = false,
        gadgetsLaunch: Bool = false,
        hasSelectedGuest: Bool = true
    ) -> Bool {
        JitBootMenuLogic.shouldPrepare(
            debuggerAttached: debuggerAttached,
            alreadyPrepared: alreadyPrepared,
            preparing: preparing,
            attemptedThisAttach: attemptedThisAttach,
            guestRunning: guestRunning,
            gadgetsLaunch: gadgetsLaunch,
            hasSelectedGuest: hasSelectedGuest
        )
    }

    @Test
    func asksAsSoonAsADebuggerAttaches() {
        // StikDebug's script detaches after a few idle seconds, so
        // the attach itself is the moment to ask, not guest boot.
        #expect(shouldPrepare())
    }

    @Test
    func doesNotAskWithoutADebuggerOrTwicePerAttach() {
        #expect(!shouldPrepare(debuggerAttached: false))
        #expect(!shouldPrepare(attemptedThisAttach: true))
        #expect(!shouldPrepare(preparing: true))
        #expect(!shouldPrepare(alreadyPrepared: true))
    }

    @Test
    func doesNotAskWhileAGuestRunsOrForGadgets() {
        #expect(!shouldPrepare(guestRunning: true))
        #expect(!shouldPrepare(gadgetsLaunch: true))
        #expect(!shouldPrepare(hasSelectedGuest: false))
    }
}
