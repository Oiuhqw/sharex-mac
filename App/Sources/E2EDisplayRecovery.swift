#if SHAREX_E2E
import AppKit

/// A display change that settles must not stop a capture. A display that stays unavailable must not block one.
@MainActor
enum E2EDisplayRecovery {
    private struct Outcome {
        let captures: Int
        let panels: Int
        let alerts: Int
        let selecting: Bool
    }

    /// Runs one Region capture. `transform` receives the number of the freeze and its tiles, and returns the tiles
    /// that the coordinator sees.
    private static func capture(_ transform: @escaping @MainActor (Int, [FrozenScreen]) -> [FrozenScreen]) async -> Outcome {
        var captures = 0
        ScreenCapture.e2eFrozenResult = { tiles in
            captures += 1
            return transform(captures, tiles)
        }
        let alerts = E2E.alertsShown, mark = E2E.markClipboard()
        E2E.coord.capture(.region)
        _ = await E2E.until(8000) { E2E.coord.overlay != nil || !E2E.coord.busy }
        let surfaces = E2E.coord.overlay?.e2eSurfaces ?? []
        let selecting = surfaces.allSatisfy { $0.window.isVisible && $0.view.phase == .selecting(.rectangle) }
            && NSPasteboard.general.changeCount == mark.change
        let outcome = Outcome(captures: captures, panels: surfaces.count, alerts: E2E.alertsShown - alerts, selecting: selecting)
        surfaces.first?.view.cancel()
        _ = await E2E.until { !E2E.coord.busy }
        ScreenCapture.e2eFrozenResult = nil
        return outcome
    }

    /// Tiles whose geometry no longer agrees with their displays, as after a display moved during the capture.
    private static func moved(_ tiles: [FrozenScreen]) -> [FrozenScreen] {
        tiles.map {
            FrozenScreen(screen: $0.screen, displayID: $0.displayID, image: $0.image,
                         frame: $0.frame.offsetBy(dx: 7, dy: 0), scale: $0.scale)
        }
    }

    static func run() async {
        let screens = NSScreen.screens.count
        guard screens >= 2, await E2E.until({ !E2E.coord.busy }) else {
            E2E.record("display-recovery-fixtures", false, ["screens": screens]); return
        }
        let settings = E2E.app.settings.value, alerts = E2E.suppressAlerts
        defer {
            ScreenCapture.e2eFixture = nil; ScreenCapture.e2eFrozenResult = nil
            E2E.suppressAlerts = alerts; E2E.setOpts { $0 = settings }
        }
        ScreenCapture.e2eFixture = E2E.checker; E2E.suppressAlerts = true
        E2E.setOpts {
            $0.options.delaySeconds = 0; $0.options.openEditor = false; $0.playSound = false; $0.saveToFile = false
        }

        func record(_ name: String, _ outcome: Outcome, captures: Int, panels: Int, alerts: Int) {
            E2E.record("display-recovery-\(name)",
                       outcome.captures == captures && outcome.panels == panels && outcome.alerts == alerts && outcome.selecting,
                       ["captures": outcome.captures, "expectedCaptures": captures, "panels": outcome.panels,
                        "expectedPanels": panels, "alerts": outcome.alerts, "screens": screens])
        }

        record("missing-display-is-captured-on-the-next-try",
               await capture { number, tiles in number == 1 ? Array(tiles.dropLast()) : tiles },
               captures: 2, panels: screens, alerts: 0)
        record("moved-display-is-captured-on-the-next-try",
               await capture { number, tiles in number == 1 ? moved(tiles) : tiles },
               captures: 2, panels: screens, alerts: 0)
        record("layout-that-never-settles-ends-with-one-alert",
               await capture { _, tiles in moved(tiles) },
               captures: 4, panels: 0, alerts: 1)
        record("capture-continues-without-a-display-that-stays-unavailable",
               await capture { _, tiles in Array(tiles.dropLast()) },
               captures: 4, panels: screens - 1, alerts: 0)
        record("next-capture-does-not-wait-for-that-display",
               await capture { _, tiles in Array(tiles.dropLast()) },
               captures: 1, panels: screens - 1, alerts: 0)
        record("returned-display-is-captured-again",
               await capture { _, tiles in tiles },
               captures: 1, panels: screens, alerts: 0)
    }
}
#endif
