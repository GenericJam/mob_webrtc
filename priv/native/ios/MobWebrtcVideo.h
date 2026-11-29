// MobWebrtcVideo.h — the seam between mob_webrtc_video_nif (ObjC; the
// per-view-id H264 decoders, fed from BEAM threads) and the view that shows
// them (MobWebrtcVideoLayerView, a UIView hosting an
// AVSampleBufferDisplayLayer).
// Both are archived into libmob_webrtc_video_nif.a by mob_dev (manifest
// lang: :cpp_archive).
//
// The SwiftUI MobWebrtcVideoView (MobWebrtcVideoView.swift) creates the view
// by class name through +viewWithViewId: and sets viewId by key, so the
// host's bridging header never imports this file.
#import <AVFoundation/AVFoundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

#ifdef __cplusplus
extern "C" {
#endif

/// Show the decoder for viewId in layer, creating the decoder if it doesn't
/// exist yet; a view mounted after frames arrived shows the last decoded
/// picture at once. Any thread.
void MobWebrtcVideoAttach(NSString *viewId, AVSampleBufferDisplayLayer *layer);

/// Stop showing viewId's decoder in layer (a no-op if another layer has
/// attached since). The decoder and its counters stay. Any thread.
void MobWebrtcVideoDetach(NSString *viewId, AVSampleBufferDisplayLayer *layer);

/// The view class. Swift reaches it by name, which is no link-time
/// reference, so the NIF calls this at load to keep the view in the link.
Class MobWebrtcVideoLayerViewClass(void);

#ifdef __cplusplus
}
#endif

@interface MobWebrtcVideoLayerView : UIView

/// A view showing the decoder for viewId (the MobWebrtc.VideoView :id).
+ (instancetype)viewWithViewId:(NSString *)viewId;

/// Settable: a new id detaches from the old decoder and attaches to the new.
@property(nonatomic, copy) NSString *viewId;

/// The MobWebrtc.VideoView :fit: @"cover" fills the view (aspect-fill,
/// cropped); anything else fits the whole picture (aspect-fit, the default).
@property(nonatomic, copy) NSString *fit;

@end

NS_ASSUME_NONNULL_END
