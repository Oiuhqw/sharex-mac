import AppKit
import ShareXCore
import ShareXAgent

/// Runs one capture: permission → delay → freeze → overlay/editor → flatten → decorate → clipboard.
@MainActor
final class CaptureCoordinator {
    private let settings: SettingsStore
    private(set) var overlay: OverlayController?
    private(set) var busy = false
    private var admissionClosed = false

    init(settings: SettingsStore) { self.settings = settings }

    func closeAdmission() throws {
        guard !busy else { throw ShareXAgent.AgentFailure(.busy, "Finish or cancel the screenshot editor before maintenance.") }
        admissionClosed = true
    }

    func capture(_ style: CaptureStyle) {
        guard !admissionClosed, !busy else { return }
        busy = true
        Perf.stamp("capture-start")
        Task { @MainActor in
            defer { if overlay == nil { busy = false } }
            do { try await run(CaptureRequest(style: style, options: settings.value.options)) }
            catch { report(error) }
        }
    }

    private func run(_ req: CaptureRequest) async throws {
        guard Permissions.requestScreenRecording() else { throw CaptureError.noPermission }
        let o = req.options
        // Esc (or a click on the timer) during the delay cancels the capture.
        guard await Countdown.run(seconds: o.delaySeconds) else { return }

        if req.style == .activeWindow {
            // Captured live and on its own, so overlapping windows and the overlay never get in the picture.
            guard let w = ScreenCapture.activeWindow() else { NSSound.beep(); return }
            try await editOrDeliver(window: w, settings: settings.value)
            return
        }
        let capture = try await freezeDisplays(for: req.style, showCursor: o.showCursor)
        let style = capture.style, frozen = capture.frozen
        var preset = capture.preset
        guard let source = DesktopImageSource(frozen: frozen) else { throw CaptureError.imageTooLarge }
        if style == .fullscreen { preset = OverlayController.Preset(displayID: 0, rect: source.bounds, desktop: true) }
        if let preset, !o.openEditor {
            let crop: CGRect
            if preset.desktop { crop = preset.rect }
            else if let display = source.layout?.displays.first(where: { $0.id == preset.displayID }), let map = source.layout {
                let placement = map.placement(display)
                crop = preset.rect.offsetBy(dx: placement.minX, dy: placement.minY)
            } else { throw CaptureError.noDisplays }
            let scale = source.scale(for: crop) ?? 1
            let renderer = Renderer(source: source, scale: scale)
            guard let image = Export.flatten(renderer: renderer, doc: EditorDocument(), crop: crop, lasso: nil) else { throw CaptureError.imageTooLarge }
            await deliver(image, scale: scale, last: style == .lastRegion ? source.layout.flatMap { LastRegion(crop: crop, layout: $0) } : nil,
                          settings: settings.value)
            return
        }

        let remember = [CaptureStyle.region, .freehand, .lastRegion].contains(style)
        let outputSettings = settings.value
        present(OverlayController(frozen: frozen, mode: style.selection, preset: preset, settings: outputSettings,
                                  onStyles: { [weak self] in self?.saveStyles($0) }) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .cancelled: self.endSession()
            case .finished(let r):
                // The overlay is already gone; stay busy until the clipboard holds the image.
                self.overlay = nil
                Task { @MainActor in
                    await self.deliver(r.image, scale: r.scale,
                                       last: remember ? r.lastRegion : nil, settings: outputSettings)
                    self.busy = false
                }
            case .pickedWindow(let w):
                self.overlay = nil   // stay busy: the live capture follows
                Task { @MainActor in
                    do { try await self.editOrDeliver(window: w, settings: outputSettings) }
                    catch { self.report(error) }
                    if self.overlay == nil { self.busy = false }
                }
            }
        })
    }

    private struct DisplayCapture {
        let style: CaptureStyle
        let preset: OverlayController.Preset?
        let frozen: [FrozenScreen]
        /// The displays of the desktop that have no tile. Nil when the style selects its own displays.
        let missing: Set<CGDirectDisplayID>?
    }

    /// The pauses between the tries of one capture. Together they stay below one second.
    private static let settlePauses: [Duration] = [.milliseconds(150), .milliseconds(300), .milliseconds(450)]
    /// The displays that had no tile after every try of the last capture. The next capture does not wait for them.
    private var unavailableDisplays: Set<CGDirectDisplayID> = []

    /// When a display connects, disconnects or changes mode, AppKit and ScreenCaptureKit disagree for a short time.
    /// A capture that meets this state runs again on the settled layout, so the user sees no error for it.
    /// After the last try, the capture continues without a display that stayed unavailable.
    private func freezeDisplays(for requested: CaptureStyle, showCursor: Bool) async throws -> DisplayCapture {
        for pause in Self.settlePauses {
            do {
                let capture = try await freezeOnce(for: requested, showCursor: showCursor)
                guard let missing = capture.missing else { return capture }
                if missing.isSubset(of: unavailableDisplays) {
                    unavailableDisplays = missing
                    return capture
                }
            } catch CaptureError.layoutChanged {} catch CaptureError.noDisplays {}
            try await Task.sleep(for: pause)
        }
        let capture = try await freezeOnce(for: requested, showCursor: showCursor)
        if let missing = capture.missing {
            if !missing.isEmpty {
                Log.capture.error("\(missing.count) display(s) stayed unavailable for capture; the capture continues without them")
            }
            unavailableDisplays = missing
        }
        return capture
    }

    private func freezeOnce(for requested: CaptureStyle, showCursor: Bool) async throws -> DisplayCapture {
        let screens = NSScreen.screens
        let layout = DesktopLayout(displays: ScreenCapture.currentDisplays())
        let savedRegion = settings.value.lastRegion
        let last = layout.flatMap { savedRegion?.resolve(layout: $0) }
        var style: CaptureStyle = requested == .lastRegion && last == nil ? .region : requested
        var targets = screens
        var preset: OverlayController.Preset?

        switch style {
        case .activeMonitor:
            let mouse = NSEvent.mouseLocation
            guard let underMouse = screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main ?? screens.first
            else { throw CaptureError.noDisplays }
            targets = [underMouse]
            preset = OverlayController.Preset(displayID: ScreenCapture.displayID(of: underMouse),
                                              rect: CGRect(origin: .zero, size: underMouse.frame.size))
        case .lastRegion:
            if let last, let layout {
                let ids = Set(layout.participants(in: last).map(\.id))
                targets = screens.filter { ids.contains(ScreenCapture.displayID(of: $0)) }
            }
        default: break
        }

        var frozen: [FrozenScreen]
        do { frozen = try await ScreenCapture.freeze(targets, showCursor: showCursor) }
        catch CaptureError.noDisplays where style == .lastRegion { frozen = [] }

        if style == .lastRegion {
            if matchesCurrentLayout(frozen), let map = DesktopImageSource(frozen: frozen)?.layout,
               let crop = savedRegion?.resolve(layout: map) {
                preset = OverlayController.Preset(displayID: 0, rect: crop, desktop: true)
            } else {
                style = .region
                frozen = try await ScreenCapture.freeze(NSScreen.screens, showCursor: showCursor)
            }
        }

        guard matchesCurrentLayout(frozen) else { throw CaptureError.layoutChanged }
        // Active Monitor and a resolved Last Region cover the displays that they selected, and those have tiles here.
        // Every other style covers the full desktop.
        let coversSelection = style == .activeMonitor || style == .lastRegion
        let desktop = Set(ScreenCapture.currentDisplays().map(\.id))
        let missing: Set<CGDirectDisplayID>? = coversSelection ? nil : desktop.subtracting(frozen.map(\.displayID))
        return DisplayCapture(style: style, preset: preset, frozen: frozen, missing: missing)
    }

    /// Every tile belongs to a current display that still has the geometry of the capture.
    private func matchesCurrentLayout(_ frozen: [FrozenScreen]) -> Bool {
        let current = ScreenCapture.currentDisplays()
        return !frozen.isEmpty && frozen.allSatisfy { current.contains(.init(id: $0.displayID, frame: $0.frame, scale: $0.scale)) }
    }

    /// A window captured live with transparent corners; border and shadow are drawn around it like any capture.
    private func editOrDeliver(window w: WindowInfo, settings snapshot: AppSettings) async throws {
        let shot = try await ScreenCapture.captureWindow(w)
        if snapshot.options.openEditor {
            var canvasSettings = snapshot
            canvasSettings.toolStyles = settings.value.toolStyles
            openCanvas(shot.image, scale: shot.scale, screen: shot.screen, title: w.title, settings: canvasSettings)
        } else { await deliver(shot.image, scale: shot.scale, last: nil, settings: snapshot) }
    }

    private func openCanvas(_ image: CGImage, scale: CGFloat, screen: NSScreen, title: String, settings outputSettings: AppSettings) {
        present(OverlayController(canvas: image, scale: scale, screen: screen, title: title.isEmpty ? "ShareX" : title,
                                  settings: outputSettings, onStyles: { [weak self] in self?.saveStyles($0) }) { [weak self] outcome in
            guard let self else { return }
            guard case .finished(let r) = outcome else { self.endSession(); return }
            self.overlay = nil
            Task { @MainActor in
                await self.deliver(r.image, scale: r.scale, last: nil, settings: outputSettings)
                self.busy = false
            }
        })
    }

    /// Per-tool styles chosen in the editor become the next capture's defaults (and survive relaunch).
    private func saveStyles(_ styles: [ShapeKind: ShapeStyle]) {
        guard styles != settings.value.toolStyles else { return }
        settings.update { $0.toolStyles = styles }
    }

    private func present(_ c: OverlayController) {
        overlay = c
        c.show()
    }

    private func endSession() {
        overlay = nil
        busy = false
    }

    func report(_ error: Error) {
        // The alerts below activate ShareX. Afterwards give focus back to the user's app (unless the alert sent
        // them elsewhere, e.g. System Settings), or ShareX stays frontmost with no window and Active Window beeps.
        let previous = NSWorkspace.shared.frontmostApplication
        defer {
            if NSWorkspace.shared.frontmostApplication == .current {
                Focus.restore(previous)
            }
        }
        switch error {
        case CaptureError.noPermission: Permissions.showDeniedAlert()
        case CaptureError.windowGone, CaptureError.imageTooLarge, CaptureError.layoutChanged, CaptureError.captureFailed:
            // Not a fault, but silent beeps leave the user guessing.
            NSApp.activate()
            CaptureAlert.show(error.localizedDescription)
        default:
            NSSound.beep()
            let ns = error as NSError
            Log.capture.error("capture failed (\(ns.domain, privacy: .public) \(ns.code, privacy: .public)): \(error.localizedDescription, privacy: .private)")
        }
    }

    /// Decorate + PNG/TIFF encode run off the main thread; the pasteboard write is on main. The saved file is
    /// the clipboard's own PNG bytes, so the two can never differ.
    private func deliver(_ flat: CGImage, scale: CGFloat, last: LastRegion?, settings s: AppSettings) async {
        let st = Perf.signposter.beginInterval("deliver")
        defer { Perf.signposter.endInterval("deliver", st) }
        let box = ImageBox(image: flat), opts = s.options
        let encoded = await Task.detached(priority: .userInitiated) { () -> Export.Encoded? in
            Export.encode(Export.decorateOffMain(box.image, options: opts, scale: scale), scale: scale)
        }.value
        guard let encoded else {
            let previous = NSWorkspace.shared.frontmostApplication
            NSApp.activate()
            CaptureAlert.show(CaptureAlert.noOutput)
            if NSWorkspace.shared.frontmostApplication == .current { Focus.restore(previous) }
            return
        }
        let delivery = ExportDelivery(encoded: encoded, folder: s.saveToFile ? s.saveFolder : nil)
        await delivery.attempt()
        await delivery.finish(playSound: s.playSound)
        if delivery.hasOutput, let last { settings.update { $0.lastRegion = last } }
    }


}

/// The one alert for a capture that produced no image.
@MainActor enum CaptureAlert {
    static let noOutput = "No image was copied or saved. Try a smaller capture or close other apps to free memory."
    static func show(_ detail: String) {
        #if SHAREX_E2E
        if E2E.suppressAlerts { E2E.alertsShown += 1; return }   // E2E seam: no modal on a headless runner
        #endif
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Screenshot could not be prepared"
        alert.informativeText = detail
        alert.runModal()
    }
}

/// Hand focus back to the app the user was in. If it is gone, terminated, or refuses activation, hide ShareX
/// so it never stays frontmost with no window (Active Window would then capture nothing and beep).
@MainActor enum Focus {
    static func restore(_ previous: NSRunningApplication?) {
        if let p = previous, p != .current, !p.isTerminated, p.activate() { return }
        NSApp.hide(nil)
    }
}
