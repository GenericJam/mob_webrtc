// MobWebrtcVideoView — the SwiftUI wrapper the ui_components registration
// instantiates (registry key "MobWebrtc_VideoView", the Mob.Component
// module-name encoding of MobWebrtc.VideoView).
//
// The UIView behind it (MobWebrtcVideoLayerView, ObjC, mob_webrtc_video_nif's
// archive) hosts the AVSampleBufferDisplayLayer the view id's decoder draws
// into. The host's bridging header doesn't import plugin headers, so this
// file reaches the class through the ObjC runtime: +viewWithViewId: by
// selector, viewId and fit by key.
import SwiftUI

private func makeVideoView(viewId: String) -> UIView {
    // The NIF refuses to load without the class (mob_webrtc_video_nif.m), so
    // a miss here means the app was linked without the plugin's archive.
    guard let cls = NSClassFromString("MobWebrtcVideoLayerView") else {
        preconditionFailure("mob_webrtc: MobWebrtcVideoLayerView is not linked into this app")
    }
    let factory: AnyObject = cls
    guard
        let view = factory.perform(
            NSSelectorFromString("viewWithViewId:"), with: viewId
        )?.takeUnretainedValue() as? UIView
    else {
        preconditionFailure(
            "mob_webrtc: +[MobWebrtcVideoLayerView viewWithViewId:] returned no view")
    }
    return view
}

private struct MobWebrtcVideoRepresentable: UIViewRepresentable {
    let viewId: String
    let fit: String

    func makeUIView(context: Context) -> UIView {
        makeVideoView(viewId: viewId)
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        uiView.setValue(viewId, forKey: "viewId")
        uiView.setValue(fit, forKey: "fit")
    }
}

public struct MobWebrtcVideoView: View {
    let props: [String: Any]

    public init(props: [String: Any]) {
        self.props = props
    }

    public var body: some View {
        let viewId = props["view_id"] as? String ?? ""
        let width = (props["width"] as? NSNumber)?.doubleValue ?? 320
        let height = (props["height"] as? NSNumber)?.doubleValue ?? 240
        let fit = props["fit"] as? String ?? "contain"
        if viewId.isEmpty {
            EmptyView()
        } else {
            MobWebrtcVideoRepresentable(viewId: viewId, fit: fit)
                .frame(width: width, height: height)
                .clipped()
        }
    }
}
