import SwiftUI
import UIKit

/// Requests geometry only for the scene hosting this anchor, and only when its display aspect
/// changes. SwiftUI frame updates and user resizing do not keep resetting the window size.
@MainActor
struct DisplayWindowGeometry: UIViewRepresentable {
    let imageSize: CGSize
    let displayID: UInt32
    let resizeRequest: DeskWindowRegistry.ResizeRequest?
    let onSizeChanged: ((CGSize) -> Void)?
    let onFailure: (String?) -> Void

    init(
        imageSize: CGSize,
        displayID: UInt32 = 0,
        resizeRequest: DeskWindowRegistry.ResizeRequest? = nil,
        onSizeChanged: ((CGSize) -> Void)? = nil,
        onFailure: @escaping (String?) -> Void
    ) {
        self.imageSize = imageSize
        self.displayID = displayID
        self.resizeRequest = resizeRequest
        self.onSizeChanged = onSizeChanged
        self.onFailure = onFailure
    }

    func makeUIView(context: Context) -> Anchor {
        let view = Anchor()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Anchor, context: Context) {
        view.imageSize = imageSize
        view.displayID = displayID
        view.resizeRequest = resizeRequest
        view.onSizeChanged = onSizeChanged
        view.onFailure = onFailure
        view.applyIfNeeded()
    }

    final class Anchor: UIView {
        var imageSize = CGSize.zero
        var displayID: UInt32 = 0
        var resizeRequest: DeskWindowRegistry.ResizeRequest?
        var onSizeChanged: ((CGSize) -> Void)?
        var onFailure: (String?) -> Void = { _ in }
        private weak var requestedScene: UIWindowScene?
        private var requestedAspect: CGFloat?
        private var appliedResizeToken: UUID?
        private var lastReportedSize: CGSize?
        private var lastReportedDisplayID: UInt32 = 0
        private var requestGeneration: UInt64 = 0
        private var failedGeneration: UInt64?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil {
                // Invalidate callbacks from a scene this anchor no longer belongs to.
                requestGeneration &+= 1
                requestedScene = nil
                requestedAspect = nil
                lastReportedSize = nil
                lastReportedDisplayID = 0
                return
            }
            applyIfNeeded()
            reportSizeIfNeeded()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            reportSizeIfNeeded()
        }

        func applyIfNeeded() {
            guard let scene = window?.windowScene else { return }
            let sizing = DisplayGeometry.windowSizing(image: imageSize)
            if let request = resizeRequest, request.token != appliedResizeToken {
                appliedResizeToken = request.token
                if DeskWindowRegistry.isValidWindowSize(request.size) {
                    var targetSize = request.size
                    if let minimum = sizing?.minimum {
                        targetSize.width = max(targetSize.width, minimum.width)
                        targetSize.height = max(targetSize.height, minimum.height)
                    }
                    requestedScene = scene
                    if sizing != nil {
                        requestedAspect = imageSize.width / imageSize.height
                    }
                    sendGeometryUpdate(
                        to: scene,
                        size: targetSize,
                        minimumSize: sizing?.minimum,
                        resizingRestrictions: .uniform
                    )
                    return
                }
            }
            guard let sizing else { return }
            let aspect = imageSize.width / imageSize.height
            guard requestedScene !== scene || requestedAspect.map({ abs($0 - aspect) > 0.0001 }) != false else { return }
            let isInitialForScene = requestedScene !== scene || requestedAspect == nil
            let current = currentWindowSize()
            let preserveCurrentSize = isInitialForScene
                && DeskWindowRegistry.isValidWindowSize(current)
                && abs((current.width / current.height) - aspect) <= 0.01
                && current.width >= sizing.minimum.width
                && current.height >= sizing.minimum.height
            requestedScene = scene
            requestedAspect = aspect
            sendGeometryUpdate(
                to: scene,
                size: preserveCurrentSize ? nil : sizing.preferred,
                minimumSize: sizing.minimum,
                resizingRestrictions: .uniform
            )
        }

        private func currentWindowSize() -> CGSize {
            if let scene = window?.windowScene {
                let sceneSize: CGSize
                if #available(visionOS 26.0, *) {
                    sceneSize = scene.effectiveGeometry.coordinateSpace.bounds.size
                } else {
                    sceneSize = scene.coordinateSpace.bounds.size
                }
                if DeskWindowRegistry.isValidWindowSize(sceneSize) { return sceneSize }
            }
            return bounds.size
        }

        private func reportSizeIfNeeded() {
            guard onSizeChanged != nil else { return }
            let size = currentWindowSize()
            guard DeskWindowRegistry.isValidWindowSize(size) else { return }
            if let last = lastReportedSize,
               lastReportedDisplayID == displayID,
               abs(last.width - size.width) <= 1,
               abs(last.height - size.height) <= 1 {
                return
            }
            lastReportedSize = size
            lastReportedDisplayID = displayID
            let reportedID = displayID
            // Publish outside UIKit layout, which can occur during a SwiftUI view update.
            Task { @MainActor [weak self] in
                guard let self, self.lastReportedSize == size, self.displayID == reportedID else { return }
                self.onSizeChanged?(size)
            }
        }

        private func sendGeometryUpdate(
            to scene: UIWindowScene,
            size: CGSize?,
            minimumSize: CGSize?,
            resizingRestrictions: UIWindowScene.ResizingRestrictions
        ) {
            requestGeneration &+= 1
            let generation = requestGeneration
            failedGeneration = nil
            // Publish outside UIViewRepresentable's update, which can occur during a
            // SwiftUI render. An older clear must not erase this request's failure.
            Task { @MainActor [weak self, weak scene] in
                guard let self, let scene, self.requestGeneration == generation,
                      self.requestedScene === scene, self.window?.windowScene === scene,
                      self.failedGeneration != generation else { return }
                self.onFailure(nil)
            }
            let preferences = UIWindowScene.GeometryPreferences.Vision(
                size: size, minimumSize: minimumSize, resizingRestrictions: resizingRestrictions
            )
            scene.requestGeometryUpdate(preferences) { [weak self, weak scene] _ in
                // No retry loop: leave the current usable window and explain the fallback.
                Task { @MainActor [weak self, weak scene] in
                    guard let self, let scene, self.requestGeneration == generation,
                          self.requestedScene === scene, self.window?.windowScene === scene else { return }
                    self.failedGeneration = generation
                    self.onFailure("The screen size could not adjust automatically. Resize the window using a lower corner.")
                }
            }
        }
    }
}
