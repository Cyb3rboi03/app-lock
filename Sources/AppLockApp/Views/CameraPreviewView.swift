import AVFoundation
import AppKit
import SwiftUI

public struct CameraPreviewView: NSViewRepresentable {
    public let session: AVCaptureSession

    public init(session: AVCaptureSession) {
        self.session = session
    }

    public func makeNSView(context: Context) -> PreviewNSView {
        let view = PreviewNSView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    public func updateNSView(_ nsView: PreviewNSView, context: Context) {
        if nsView.previewLayer.session !== session {
            nsView.previewLayer.session = session
        }
        if let connection = nsView.previewLayer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
    }

    public final class PreviewNSView: NSView {
        public let previewLayer = AVCaptureVideoPreviewLayer()

        public override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer = previewLayer
        }

        required init?(coder: NSCoder) {
            fatalError("init(coder:) has not been implemented")
        }

        public override func layout() {
            super.layout()
            previewLayer.frame = bounds
        }
    }
}

/// Draws a live Vision face-tracking bounding box over the mirrored webcam preview.
public struct FaceBoundingOverlay: View {
    public let normalizedBox: CGRect?
    public let isMatchConfirmed: Bool
    public let livenessConfirmed: Bool

    public init(normalizedBox: CGRect?, isMatchConfirmed: Bool, livenessConfirmed: Bool) {
        self.normalizedBox = normalizedBox
        self.isMatchConfirmed = isMatchConfirmed
        self.livenessConfirmed = livenessConfirmed
    }

    public var body: some View {
        GeometryReader { geo in
            if let box = normalizedBox {
                // Vision normalized box has bottom-left origin; preview is horizontally mirrored.
                let width = box.width * geo.size.width
                let height = box.height * geo.size.height
                let x = (1.0 - box.maxX) * geo.size.width
                let y = (1.0 - box.maxY) * geo.size.height

                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(strokeColor, lineWidth: 2.5)
                    .frame(width: width, height: height)
                    .position(x: x + width * 0.5, y: y + height * 0.5)
                    .animation(.easeOut(duration: 0.12), value: box)
            }
        }
        .allowsHitTesting(false)
    }

    private var strokeColor: Color {
        if isMatchConfirmed { return .green }
        if livenessConfirmed { return .cyan }
        return .yellow
    }
}
