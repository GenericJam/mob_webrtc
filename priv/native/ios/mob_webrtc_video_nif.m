/* mob_webrtc_video_nif — iOS H264 decode into MobWebrtcVideoLayerView
 * (Objective-C, -fobjc-arc).
 *
 * One decoder per view id, in a registry the NIF and the view share
 * (MobWebrtcVideo.h); it exists from the first frame or the first view
 * mount. video_frame/3 copies the Annex-B access unit and queues it on the
 * decoder's serial queue, so a BEAM scheduler never waits on VideoToolbox.
 * On that queue the access unit's SPS/PPS become a CMVideoFormatDescription
 * (a new pair recreates the VTDecompressionSession), its slices are
 * rewritten from start codes to 4-byte lengths (AVCC) and decoded
 * synchronously, and the picture is enqueued, display-immediately, into the
 * attached view's AVSampleBufferDisplayLayer.
 *
 * Frames before the first IDR, and after a decode error until the next IDR,
 * are dropped and counted; needs_keyframe says so to MobWebrtc.Video, which
 * asks the sender for one. Contract: src/mob_webrtc_video_nif.erl.
 */
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <os/lock.h>
#include <erl_nif.h>

#import "MobWebrtcVideo.h"

enum {
  kNalSlice = 1,
  kNalIdr = 5,
  kNalSei = 6,
  kNalSps = 7,
  kNalPps = 8,
};

// ── Annex-B parsing ─────────────────────────────────────────────────────────

typedef struct {
  const uint8_t *data;
  size_t size;
} mwv_nal;

// Index of the next 00 00 01 at or after from, or n.
static size_t mwv_next_start(const uint8_t *p, size_t n, size_t from) {
  for (size_t i = from; i + 2 < n; i++) {
    if (p[i] == 0 && p[i + 1] == 0 && p[i + 2] == 1)
      return i;
  }
  return n;
}

// The NAL units of an Annex-B buffer, without start codes. The zero byte of
// a following 4-byte start code (and trailing_zero_8bits) is trimmed, as it
// belongs to the start code. Returns the count written to out (at most max).
static size_t mwv_split(const uint8_t *p, size_t n, mwv_nal *out, size_t max) {
  size_t count = 0;
  size_t start = mwv_next_start(p, n, 0);
  while (start < n && count < max) {
    size_t from = start + 3;
    size_t next = mwv_next_start(p, n, from);
    size_t to = next;
    while (to > from && p[to - 1] == 0)
      to--;
    if (to > from)
      out[count++] = (mwv_nal){p + from, to - from};
    start = next;
  }
  return count;
}

// ── Decoder ─────────────────────────────────────────────────────────────────

@interface MWVDecoder : NSObject
@property(nonatomic, readonly) dispatch_queue_t queue;
// Set and cleared under the registry lock; read (weakly) from the queue.
@property(atomic, weak, nullable) AVSampleBufferDisplayLayer *layer;
- (instancetype)initWithViewId:(NSString *)viewId;
/// frames_in++; the generation the frame belongs to.
- (uint64_t)admitFrame;
- (void)decode:(NSData *)accessUnit pts:(int64_t)ptsUs generation:(uint64_t)gen;
- (NSDictionary *)stats;
/// Zero the counters; frames queued before this are skipped.
- (void)resetCounters;
/// Queue-only: drop the session, parameter sets and picture.
- (void)teardown;
/// Queue-only: show the last decoded picture in the attached layer.
- (void)showLastFrame;
@end

@implementation MWVDecoder {
  os_unfair_lock _lock; // guards the counters and _generation
  uint64_t _generation;
  uint64_t _framesIn, _framesDecoded, _framesDropped, _decodeErrors;
  int64_t _width, _height;
  BOOL _needsKeyframe;
  NSString *_lastError;

  // Queue-only.
  NSData *_sps, *_pps;
  CMVideoFormatDescriptionRef _format;
  VTDecompressionSessionRef _session;
  CMVideoFormatDescriptionRef _displayFormat;
  CMSampleBufferRef _lastFrame;
}

- (instancetype)initWithViewId:(NSString *)viewId {
  self = [super init];
  if (self) {
    _lock = OS_UNFAIR_LOCK_INIT;
    _needsKeyframe = YES;
    NSString *label = [@"mob_webrtc.video." stringByAppendingString:viewId];
    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(
        DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
    _queue = dispatch_queue_create(label.UTF8String, attr);
  }
  return self;
}

- (void)dealloc {
  [self teardown];
}

- (uint64_t)admitFrame {
  os_unfair_lock_lock(&_lock);
  _framesIn++;
  uint64_t gen = _generation;
  os_unfair_lock_unlock(&_lock);
  return gen;
}

- (NSDictionary *)stats {
  os_unfair_lock_lock(&_lock);
  NSDictionary *stats = @{
    @"frames_in" : @(_framesIn),
    @"frames_decoded" : @(_framesDecoded),
    @"frames_dropped" : @(_framesDropped),
    @"decode_errors" : @(_decodeErrors),
    @"width" : @(_width),
    @"height" : @(_height),
    @"needs_keyframe" : @(_needsKeyframe),
    @"last_error" : _lastError ?: [NSNull null],
  };
  os_unfair_lock_unlock(&_lock);
  return stats;
}

- (void)resetCounters {
  os_unfair_lock_lock(&_lock);
  _generation++;
  _framesIn = _framesDecoded = _framesDropped = _decodeErrors = 0;
  _width = _height = 0;
  _needsKeyframe = YES;
  _lastError = nil;
  os_unfair_lock_unlock(&_lock);
}

- (BOOL)isCurrent:(uint64_t)gen {
  os_unfair_lock_lock(&_lock);
  BOOL current = gen == _generation;
  os_unfair_lock_unlock(&_lock);
  return current;
}

- (BOOL)needsKeyframe {
  os_unfair_lock_lock(&_lock);
  BOOL needs = _needsKeyframe;
  os_unfair_lock_unlock(&_lock);
  return needs;
}

- (void)countDropped:(uint64_t)gen {
  os_unfair_lock_lock(&_lock);
  if (gen == _generation)
    _framesDropped++;
  os_unfair_lock_unlock(&_lock);
}

- (void)keyframeAccepted:(uint64_t)gen {
  os_unfair_lock_lock(&_lock);
  if (gen == _generation)
    _needsKeyframe = NO;
  os_unfair_lock_unlock(&_lock);
}

// A failed frame: counted as an error, and nothing decodes again until an IDR.
- (void)fail:(NSString *)what status:(OSStatus)status generation:(uint64_t)gen {
  NSString *message = [NSString stringWithFormat:@"%@: OSStatus %d", what, (int)status];
  os_unfair_lock_lock(&_lock);
  if (gen == _generation) {
    _decodeErrors++;
    _needsKeyframe = YES;
    _lastError = message;
  }
  os_unfair_lock_unlock(&_lock);
  NSLog(@"[mob_webrtc] video decode: %@", message);
}

- (void)countDecoded:(CVImageBufferRef)image generation:(uint64_t)gen {
  int64_t w = (int64_t)CVPixelBufferGetWidth(image);
  int64_t h = (int64_t)CVPixelBufferGetHeight(image);
  os_unfair_lock_lock(&_lock);
  if (gen == _generation) {
    _framesDecoded++;
    _width = w;
    _height = h;
  }
  os_unfair_lock_unlock(&_lock);
}

- (void)invalidateSession {
  if (_session) {
    VTDecompressionSessionWaitForAsynchronousFrames(_session);
    VTDecompressionSessionInvalidate(_session);
    CFRelease(_session);
    _session = NULL;
  }
}

- (void)teardown {
  [self invalidateSession];
  if (_format) {
    CFRelease(_format);
    _format = NULL;
  }
  if (_displayFormat) {
    CFRelease(_displayFormat);
    _displayFormat = NULL;
  }
  if (_lastFrame) {
    CFRelease(_lastFrame);
    _lastFrame = NULL;
  }
  _sps = nil;
  _pps = nil;
  [self.layer.sampleBufferRenderer flushWithRemovalOfDisplayedImage:YES completionHandler:nil];
}

// A new SPS/PPS pair: a new format description and, on the next frame, a new
// session. NO (and an error counted) if VideoToolbox rejects the pair.
- (BOOL)updateParameterSets:(mwv_nal)sps pps:(mwv_nal)pps generation:(uint64_t)gen {
  NSData *spsData = [NSData dataWithBytes:sps.data length:sps.size];
  NSData *ppsData = [NSData dataWithBytes:pps.data length:pps.size];
  if (_format && [spsData isEqualToData:_sps] && [ppsData isEqualToData:_pps])
    return YES;

  const uint8_t *sets[2] = {sps.data, pps.data};
  const size_t sizes[2] = {sps.size, pps.size};
  CMVideoFormatDescriptionRef format = NULL;
  OSStatus status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
      kCFAllocatorDefault, 2, sets, sizes, 4, &format);
  if (status != noErr) {
    [self fail:@"CMVideoFormatDescriptionCreateFromH264ParameterSets" status:status generation:gen];
    return NO;
  }
  [self invalidateSession];
  if (_format)
    CFRelease(_format);
  _format = format;
  _sps = spsData;
  _pps = ppsData;
  return YES;
}

- (BOOL)ensureSession:(uint64_t)gen {
  if (_session)
    return YES;
  NSDictionary *attrs = @{
    (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
    (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
  };
  OSStatus status = VTDecompressionSessionCreate(kCFAllocatorDefault, _format, NULL,
                                                 (__bridge CFDictionaryRef)attrs, NULL, &_session);
  if (status != noErr) {
    _session = NULL;
    [self fail:@"VTDecompressionSessionCreate" status:status generation:gen];
    return NO;
  }
  VTSessionSetProperty(_session, kVTDecompressionPropertyKey_RealTime, kCFBooleanTrue);
  return YES;
}

// The access unit's slices (and SEI) as one AVCC sample: each NAL behind a
// 4-byte big-endian length.
- (CMSampleBufferRef)sampleFrom:(const mwv_nal *)nals
                          count:(size_t)count
                            pts:(int64_t)ptsUs CF_RETURNS_RETAINED {
  size_t total = 0;
  for (size_t i = 0; i < count; i++)
    total += 4 + nals[i].size;
  uint8_t *avcc = malloc(total);
  if (!avcc)
    return NULL;
  uint8_t *w = avcc;
  for (size_t i = 0; i < count; i++) {
    uint32_t len = CFSwapInt32HostToBig((uint32_t)nals[i].size);
    memcpy(w, &len, 4);
    memcpy(w + 4, nals[i].data, nals[i].size);
    w += 4 + nals[i].size;
  }

  CMBlockBufferRef block = NULL;
  if (CMBlockBufferCreateWithMemoryBlock(kCFAllocatorDefault, avcc, total, kCFAllocatorMalloc,
                                         NULL, 0, total, 0, &block) != noErr) {
    free(avcc);
    return NULL;
  }
  CMSampleTimingInfo timing = {
      .duration = kCMTimeInvalid,
      .presentationTimeStamp = CMTimeMake(ptsUs, 1000000),
      .decodeTimeStamp = kCMTimeInvalid,
  };
  CMSampleBufferRef sample = NULL;
  OSStatus status = CMSampleBufferCreateReady(kCFAllocatorDefault, block, _format, 1, 1, &timing,
                                              1, &total, &sample);
  CFRelease(block);
  return status == noErr ? sample : NULL;
}

- (void)decode:(NSData *)accessUnit pts:(int64_t)ptsUs generation:(uint64_t)gen {
  if (![self isCurrent:gen])
    return;

  mwv_nal all[64];
  size_t n = mwv_split(accessUnit.bytes, accessUnit.length, all, 64);
  mwv_nal slices[64];
  size_t sliceCount = 0;
  mwv_nal sps = {0}, pps = {0};
  BOOL idr = NO, vcl = NO;
  for (size_t i = 0; i < n; i++) {
    int type = all[i].data[0] & 0x1F;
    if (type == kNalSps && !sps.data)
      sps = all[i];
    else if (type == kNalPps && !pps.data)
      pps = all[i];
    else if (type >= kNalSlice && type <= kNalSei) {
      slices[sliceCount++] = all[i];
      vcl = vcl || type != kNalSei;
      idr = idr || type == kNalIdr;
    }
  }

  if (sps.data && pps.data && ![self updateParameterSets:sps pps:pps generation:gen])
    return;
  if (!vcl || (!idr && [self needsKeyframe]) || (idr && !_format)) {
    [self countDropped:gen];
    return;
  }
  if (![self ensureSession:gen])
    return;
  if (idr)
    [self keyframeAccepted:gen];

  CMSampleBufferRef sample = [self sampleFrom:slices count:sliceCount pts:ptsUs];
  if (!sample) {
    [self fail:@"CMSampleBufferCreateReady" status:kCMSampleBufferError_AllocationFailed
        generation:gen];
    return;
  }

  // Decoded synchronously (no asynchronous-decompression flag), then waited
  // for, so the output is back on this queue before the block's stack goes.
  __block OSStatus outStatus = noErr;
  __block BOOL called = NO, dropped = NO;
  __block CVImageBufferRef image = NULL;
  OSStatus status = VTDecompressionSessionDecodeFrameWithOutputHandler(
      _session, sample, 0, NULL,
      ^(OSStatus st, VTDecodeInfoFlags info, CVImageBufferRef buffer, CMTime pts, CMTime dur) {
        (void)pts;
        (void)dur;
        called = YES;
        outStatus = st;
        dropped = (info & kVTDecodeInfo_FrameDropped) != 0;
        if (buffer)
          image = CVBufferRetain(buffer);
      });
  CFRelease(sample);
  if (status == noErr)
    VTDecompressionSessionWaitForAsynchronousFrames(_session);

  if (status != noErr || (called && outStatus != noErr)) {
    // The session is rebuilt at the next IDR: one that saw bad data keeps
    // failing even on a clean keyframe, and one invalidated by the app going
    // to the background can't decode at all.
    [self invalidateSession];
    [self fail:@"VTDecompressionSessionDecodeFrame"
            status:status != noErr ? status : outStatus
        generation:gen];
  } else if (image) {
    [self countDecoded:image generation:gen];
    [self present:image pts:CMTimeMake(ptsUs, 1000000)];
  } else if (dropped) {
    [self countDropped:gen];
  } else {
    [self fail:@"VTDecompressionSessionDecodeFrame (no image)" status:noErr generation:gen];
  }
  if (image)
    CVBufferRelease(image);
}

// Wrap the picture in a display-immediately sample buffer, keep it for a
// view that attaches later, and show it in the attached layer.
- (void)present:(CVImageBufferRef)image pts:(CMTime)pts {
  if (!_displayFormat || !CMVideoFormatDescriptionMatchesImageBuffer(_displayFormat, image)) {
    if (_displayFormat)
      CFRelease(_displayFormat);
    _displayFormat = NULL;
    if (CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault, image,
                                                     &_displayFormat) != noErr)
      return;
  }
  CMSampleTimingInfo timing = {
      .duration = kCMTimeInvalid, .presentationTimeStamp = pts, .decodeTimeStamp = kCMTimeInvalid};
  CMSampleBufferRef frame = NULL;
  if (CMSampleBufferCreateReadyWithImageBuffer(kCFAllocatorDefault, image, _displayFormat, &timing,
                                               &frame) != noErr)
    return;
  CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(frame, YES);
  CFMutableDictionaryRef first = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
  CFDictionarySetValue(first, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);

  if (_lastFrame)
    CFRelease(_lastFrame);
  _lastFrame = frame;
  [self showLastFrame];
}

- (void)showLastFrame {
  AVSampleBufferDisplayLayer *layer = self.layer;
  if (!layer || !_lastFrame)
    return;
  AVSampleBufferVideoRenderer *renderer = layer.sampleBufferRenderer;
  if (renderer.status == AVQueuedSampleBufferRenderingStatusFailed ||
      renderer.requiresFlushToResumeDecoding)
    [renderer flush];
  [renderer enqueueSampleBuffer:_lastFrame];
}

@end

// ── Registry (view id → decoder), shared with MobWebrtcVideoLayerView ───────

static os_unfair_lock g_registry_lock = OS_UNFAIR_LOCK_INIT;
static NSMutableDictionary<NSString *, MWVDecoder *> *g_registry;

// Caller holds g_registry_lock.
static MWVDecoder *mwv_decoder(NSString *viewId, BOOL create) {
  if (!g_registry)
    g_registry = [NSMutableDictionary dictionary];
  MWVDecoder *decoder = g_registry[viewId];
  if (!decoder && create) {
    decoder = [[MWVDecoder alloc] initWithViewId:viewId];
    g_registry[viewId] = decoder;
  }
  return decoder;
}

void MobWebrtcVideoAttach(NSString *viewId, AVSampleBufferDisplayLayer *layer) {
  os_unfair_lock_lock(&g_registry_lock);
  MWVDecoder *decoder = mwv_decoder(viewId, YES);
  decoder.layer = layer;
  os_unfair_lock_unlock(&g_registry_lock);
  dispatch_async(decoder.queue, ^{
    [decoder showLastFrame];
  });
}

void MobWebrtcVideoDetach(NSString *viewId, AVSampleBufferDisplayLayer *layer) {
  os_unfair_lock_lock(&g_registry_lock);
  MWVDecoder *decoder = mwv_decoder(viewId, NO);
  if (decoder.layer == layer)
    decoder.layer = nil;
  os_unfair_lock_unlock(&g_registry_lock);
}

// ── NIFs ────────────────────────────────────────────────────────────────────

static NSString *mwv_view_id(ErlNifEnv *env, ERL_NIF_TERM term) {
  ErlNifBinary bin;
  if (!enif_inspect_binary(env, term, &bin) || bin.size == 0)
    return nil;
  return [[NSString alloc] initWithBytes:bin.data length:bin.size encoding:NSUTF8StringEncoding];
}

static ERL_NIF_TERM mwv_atom(ErlNifEnv *env, const char *name) {
  return enif_make_atom(env, name);
}

static ERL_NIF_TERM nif_video_frame(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
  (void)argc;
  NSString *viewId = mwv_view_id(env, argv[0]);
  ErlNifBinary au;
  ErlNifSInt64 pts;
  if (!viewId || !enif_inspect_binary(env, argv[1], &au) || !enif_get_int64(env, argv[2], &pts))
    return enif_make_badarg(env);

  NSData *copy = [NSData dataWithBytes:au.data length:au.size];
  os_unfair_lock_lock(&g_registry_lock);
  MWVDecoder *decoder = mwv_decoder(viewId, YES);
  os_unfair_lock_unlock(&g_registry_lock);
  uint64_t gen = [decoder admitFrame];
  dispatch_async(decoder.queue, ^{
    [decoder decode:copy pts:pts generation:gen];
  });
  return mwv_atom(env, "ok");
}

static ERL_NIF_TERM nif_video_stats(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
  (void)argc;
  NSString *viewId = mwv_view_id(env, argv[0]);
  if (!viewId)
    return enif_make_badarg(env);
  os_unfair_lock_lock(&g_registry_lock);
  MWVDecoder *decoder = mwv_decoder(viewId, NO);
  os_unfair_lock_unlock(&g_registry_lock);
  if (!decoder)
    return enif_make_tuple2(env, mwv_atom(env, "error"), mwv_atom(env, "no_view"));

  NSDictionary *stats = [decoder stats];
  ERL_NIF_TERM map = enif_make_new_map(env);
  for (NSString *key in stats) {
    id value = stats[key];
    ERL_NIF_TERM term;
    if ([key isEqualToString:@"needs_keyframe"]) {
      term = mwv_atom(env, [value boolValue] ? "true" : "false");
    } else if (value == [NSNull null]) {
      term = mwv_atom(env, "undefined");
    } else if ([value isKindOfClass:[NSString class]]) {
      NSData *utf8 = [value dataUsingEncoding:NSUTF8StringEncoding];
      unsigned char *buf = enif_make_new_binary(env, utf8.length, &term);
      memcpy(buf, utf8.bytes, utf8.length);
    } else {
      term = enif_make_int64(env, [value longLongValue]);
    }
    enif_make_map_put(env, map, mwv_atom(env, key.UTF8String), term, &map);
  }
  return map;
}

static ERL_NIF_TERM nif_video_reset(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
  (void)argc;
  NSString *viewId = mwv_view_id(env, argv[0]);
  if (!viewId)
    return enif_make_badarg(env);
  // A mounted view keeps its (now fresh) decoder; otherwise the id is
  // forgotten until its next frame or mount.
  os_unfair_lock_lock(&g_registry_lock);
  MWVDecoder *decoder = mwv_decoder(viewId, NO);
  [decoder resetCounters];
  if (decoder && !decoder.layer)
    [g_registry removeObjectForKey:viewId];
  os_unfair_lock_unlock(&g_registry_lock);
  if (decoder)
    dispatch_async(decoder.queue, ^{
      [decoder teardown];
    });
  return mwv_atom(env, "ok");
}

static int load(ErlNifEnv *env, void **priv_data, ERL_NIF_TERM load_info) {
  (void)env;
  (void)priv_data;
  (void)load_info;
  // Keeps the view's object file in the link (MobWebrtcVideo.h); without it
  // every view would be missing, so refuse to load.
  return MobWebrtcVideoLayerViewClass() == Nil ? 1 : 0;
}

static ErlNifFunc nif_funcs[] = {
    {"video_frame", 3, nif_video_frame, 0},
    {"video_stats", 1, nif_video_stats, 0},
    {"video_reset", 1, nif_video_reset, 0},
};

ERL_NIF_INIT(mob_webrtc_video_nif, nif_funcs, load, NULL, NULL, NULL)
