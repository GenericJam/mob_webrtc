// MobWebrtcVideoLayerView — a UIView whose backing layer is the
// AVSampleBufferDisplayLayer one view id's decoder (mob_webrtc_video_nif.m)
// enqueues decoded pictures into: aspect-fit (or aspect-fill for fit "cover")
// on black.
#import "MobWebrtcVideo.h"

Class MobWebrtcVideoLayerViewClass(void) { return [MobWebrtcVideoLayerView class]; }

@implementation MobWebrtcVideoLayerView

+ (Class)layerClass {
  return [AVSampleBufferDisplayLayer class];
}

+ (instancetype)viewWithViewId:(NSString *)viewId {
  MobWebrtcVideoLayerView *view = [[self alloc] initWithFrame:CGRectZero];
  view.viewId = viewId;
  return view;
}

- (instancetype)initWithFrame:(CGRect)frame {
  self = [super initWithFrame:frame];
  if (self) {
    _viewId = @"";
    _fit = @"contain";
    self.backgroundColor = UIColor.blackColor;
    self.clipsToBounds = YES;
    AVSampleBufferDisplayLayer *layer = [self displayLayer];
    layer.videoGravity = AVLayerVideoGravityResizeAspect;
    layer.backgroundColor = UIColor.blackColor.CGColor;
  }
  return self;
}

- (AVSampleBufferDisplayLayer *)displayLayer {
  return (AVSampleBufferDisplayLayer *)self.layer;
}

- (void)setFit:(NSString *)fit {
  _fit = [fit copy] ?: @"contain";
  [self displayLayer].videoGravity = [_fit isEqualToString:@"cover"]
                                         ? AVLayerVideoGravityResizeAspectFill
                                         : AVLayerVideoGravityResizeAspect;
}

- (void)setViewId:(NSString *)viewId {
  NSString *next = [viewId copy] ?: @"";
  if ([next isEqualToString:_viewId])
    return;
  if (_viewId.length > 0)
    MobWebrtcVideoDetach(_viewId, [self displayLayer]);
  _viewId = next;
  if (_viewId.length > 0)
    MobWebrtcVideoAttach(_viewId, [self displayLayer]);
}

- (void)dealloc {
  if (_viewId.length > 0)
    MobWebrtcVideoDetach(_viewId, [self displayLayer]);
}

@end
