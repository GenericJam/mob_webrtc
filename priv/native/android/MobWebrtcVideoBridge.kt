// MobWebrtcVideoBridge — Android half of mob_webrtc_video_nif and the
// MobWebrtc_VideoView native view.
//
// One VideoDecoder per view id: a MediaCodec "video/avc" decoder running in
// async mode on its own HandlerThread, configured from the SPS/PPS of the first
// IDR access unit and rendering into the Surface of the view mounted under the
// same id (or decoding without output when no view is mounted). The NIF calls
// (videoFrame / videoStats / videoReset) run on BEAM scheduler threads and only
// count, copy-free enqueue (a Handler post) or read volatile counters; every
// MediaCodec call happens on the decoder thread.
//
// Semantics and stats keys: src/mob_webrtc_video_nif.erl.
package io.mob.webrtc

import android.content.Context
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Handler
import android.os.HandlerThread
import android.os.Looper
import android.util.Log
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.widget.FrameLayout
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.runtime.Composable
import androidx.compose.runtime.key
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clipToBounds
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import java.io.IOException
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong

private const val TAG = "MobWebrtc"

object MobWebrtcVideoBridge {
    // videoFrame return codes, mirrored in mob_webrtc_video_nif.zig. 0 is what
    // a thrown exception leaves behind on the native side, so it is never used.
    const val FRAME_QUEUED = 1
    const val FRAME_QUEUE_FULL = 2

    @JvmStatic external fun nativeRegister()

    // Guards the maps below: a decoder created by a frame and a surface
    // attached by a view must meet whichever comes first.
    private val lock = Any()
    private val decoders = HashMap<String, VideoDecoder>()
    private val surfaces = HashMap<String, Surface>()
    private val views = HashMap<String, VideoSurfaceLayout>()
    private val retiring = HashMap<String, CountDownLatch>()
    private val main = Handler(Looper.getMainLooper())

    @JvmStatic
    fun register() {
        nativeRegister()
    }

    // ── NIF entry points (BEAM scheduler threads: no MediaCodec here) ─────

    @JvmStatic
    fun videoFrame(
        viewId: ByteArray,
        accessUnit: ByteArray,
        ptsUs: Long,
    ): Int = if (decoderFor(String(viewId, Charsets.UTF_8)).submit(accessUnit, ptsUs)) FRAME_QUEUED else FRAME_QUEUE_FULL

    /** Packed counters (layout in mob_webrtc_video_nif.zig); empty = no decoder. */
    @JvmStatic
    fun videoStats(viewId: ByteArray): ByteArray {
        val decoder = synchronized(lock) { decoders[String(viewId, Charsets.UTF_8)] } ?: return ByteArray(0)
        return decoder.statsSnapshot()
    }

    /**
     * Drops the id's decoder and its counters. A mounted view keeps a decoder
     * (fresh counters), as it has one from mount.
     */
    @JvmStatic
    fun videoReset(viewId: ByteArray) {
        val id = String(viewId, Charsets.UTF_8)
        synchronized(lock) {
            decoders.remove(id)?.let { retiring[id] = it.release() }
            if (views.containsKey(id)) decoders[id] = newDecoder(id)
        }
    }

    // ── View side (main thread) ───────────────────────────────────────────

    internal fun decoderFor(viewId: String): VideoDecoder = synchronized(lock) { decoders.getOrPut(viewId) { newDecoder(viewId) } }

    // Under [lock]. A replacement waits for its predecessor to let go of the
    // view's surface: a Surface takes one producer at a time. The decoder
    // starts with the mounted view's fit.
    private fun newDecoder(viewId: String) = VideoDecoder(viewId, surfaces[viewId], retiring.remove(viewId), views[viewId]?.cover == true)

    internal fun viewAttached(
        viewId: String,
        view: VideoSurfaceLayout,
    ) {
        val decoder =
            synchronized(lock) {
                views[viewId] = view
                decoders.getOrPut(viewId) { newDecoder(viewId) }
            }
        view.setVideoSize(decoder.width, decoder.height)
        decoder.setCover(view.cover)
    }

    internal fun viewDetached(
        viewId: String,
        view: VideoSurfaceLayout,
    ) {
        synchronized(lock) { if (views[viewId] === view) views.remove(viewId) }
    }

    /** The mounted view's fit changed: the decoder crops (cover) or not. */
    internal fun coverChanged(
        viewId: String,
        view: VideoSurfaceLayout,
    ) {
        val decoder = synchronized(lock) { if (views[viewId] === view) decoders[viewId] else null }
        decoder?.setCover(view.cover)
    }

    /**
     * The view's surface appeared (non-null) or is about to be destroyed
     * (null). The null case returns only once the decoder has stopped
     * rendering into it: SurfaceHolder.Callback.surfaceDestroyed requires it.
     */
    internal fun surfaceChanged(
        viewId: String,
        surface: Surface?,
    ) {
        val decoder =
            synchronized(lock) {
                if (surface == null) surfaces.remove(viewId) else surfaces[viewId] = surface
                decoders[viewId]
            }
        decoder?.setSurface(surface)
    }

    /** Decoder thread → the mounted view, for aspect-fit layout. */
    internal fun videoSizeChanged(
        viewId: String,
        width: Int,
        height: Int,
    ) {
        main.post { synchronized(lock) { views[viewId] }?.setVideoSize(width, height) }
    }
}

/**
 * One H264 stream's MediaCodec decoder. Public methods are thread-safe;
 * everything prefixed "on" and the codec state run on [thread] only.
 */
internal class VideoDecoder(
    private val viewId: String,
    initialSurface: Surface?,
    predecessorReleased: CountDownLatch?,
    initialCover: Boolean,
) {
    private class Frame(
        val data: ByteArray,
        val ptsUs: Long,
        val gap: Int,
    )

    companion object {
        private const val MIME = "video/avc"

        // Access units accepted but not yet handed to MediaCodec (posted or
        // waiting for an input buffer): one second at 30 fps.
        private const val MAX_PENDING = 30
    }

    private val thread = HandlerThread("mob_webrtc-video-$viewId").apply { start() }
    private val handler = Handler(thread.looper)

    init {
        predecessorReleased?.let { latch ->
            handler.post {
                if (!latch.await(2, TimeUnit.SECONDS)) {
                    Log.w(TAG, "[mob_webrtc] video $viewId: previous decoder still releasing after 2 s")
                }
            }
        }
    }

    // Readback, written by any thread, read by videoStats.
    private val framesIn = AtomicLong()
    private val framesDecoded = AtomicLong()
    private val framesDropped = AtomicLong()
    private val decodeErrors = AtomicLong()

    @Volatile var width = 0
        private set

    @Volatile var height = 0
        private set

    @Volatile private var needsKeyframe = true

    @Volatile private var lastError: String? = null

    private val pending = AtomicInteger()

    // Bumped when submit drops a frame: a frame carrying a newer gap than the
    // decoder last saw follows a hole in the stream, so it needs an IDR.
    private val gapGeneration = AtomicInteger()

    // ── Decoder-thread state ─────────────────────────────────────────────
    private var surface: Surface? = initialSurface
    private var codec: MediaCodec? = null
    private var codecHasSurface = false
    private var cover = initialCover
    private var sps: ByteArray? = null
    private var pps: ByteArray? = null
    private var waitingForKeyframe = true
    private var seenGap = 0
    private var released = false
    private val inputQueue = ArrayDeque<Frame>()
    private val freeInputs = ArrayDeque<Int>()

    // Access units inside the codec (queued, no picture out yet). A teardown
    // loses them, so they count as dropped: frames_in then always equals
    // decoded + dropped + whatever is still on its way.
    private var inCodec = 0

    /** BEAM thread. False when the queue is full (the frame is dropped). */
    fun submit(
        accessUnit: ByteArray,
        ptsUs: Long,
    ): Boolean {
        framesIn.incrementAndGet()
        if (pending.incrementAndGet() > MAX_PENDING) {
            pending.decrementAndGet()
            framesDropped.incrementAndGet()
            gapGeneration.incrementAndGet()
            needsKeyframe = true
            return false
        }
        val frame = Frame(accessUnit, ptsUs, gapGeneration.get())
        if (!handler.post { onAccessUnit(frame) }) {
            // The decoder was reset under us: its thread is gone.
            drop(1)
        }
        return true
    }

    fun statsSnapshot(): ByteArray {
        val err = lastError?.toByteArray(Charsets.UTF_8)
        val buf = ByteBuffer.allocate(6 * 8 + 1 + (err?.size ?: 0)).order(ByteOrder.LITTLE_ENDIAN)
        buf.putLong(framesIn.get())
        buf.putLong(framesDecoded.get())
        buf.putLong(framesDropped.get())
        buf.putLong(decodeErrors.get())
        buf.putLong(width.toLong())
        buf.putLong(height.toLong())
        var flags = 0
        if (needsKeyframe) flags = flags or 1
        if (err != null) flags = flags or 2
        buf.put(flags.toByte())
        if (err != null) buf.put(err)
        return buf.array()
    }

    /**
     * Any thread. A new surface is switched to in place when the codec already
     * renders to one; otherwise (first surface, or the surface going away) the
     * codec is torn down and rebuilt at the next IDR. Blocks until the decoder
     * thread has applied it, so a destroyed surface is never rendered to.
     */
    fun setSurface(newSurface: Surface?) {
        val done = CountDownLatch(1)
        if (!handler.post {
                onSurface(newSurface)
                done.countDown()
            }
        ) {
            return
        }
        if (!done.await(2, TimeUnit.SECONDS)) {
            Log.w(TAG, "[mob_webrtc] video $viewId: decoder thread did not apply the surface change within 2 s")
        }
    }

    /** Any thread. Cover crops the picture to the surface's aspect ratio. */
    fun setCover(cover: Boolean) {
        handler.post { onCover(cover) }
    }

    /** Any thread. The latch opens once the codec (and its surface) is released. */
    fun release(): CountDownLatch {
        val done = CountDownLatch(1)
        val posted =
            handler.post {
                releaseCodec()
                released = true
                thread.quitSafely()
                done.countDown()
            }
        if (!posted) done.countDown()
        return done
    }

    // ── Decoder thread ───────────────────────────────────────────────────

    private fun drop(n: Int) {
        if (n == 0) return
        pending.addAndGet(-n)
        framesDropped.addAndGet(n.toLong())
    }

    private fun waitForKeyframe() {
        waitingForKeyframe = true
        needsKeyframe = true
    }

    private fun onAccessUnit(frame: Frame) {
        if (released) return drop(1)
        if (frame.gap != seenGap) {
            seenGap = frame.gap
            waitForKeyframe()
        }
        val units = H264.nalUnits(frame.data)
        val idr = units.any { H264.type(frame.data, it) == H264.NAL_IDR }
        if (!idr) {
            if (waitingForKeyframe) {
                needsKeyframe = true
                return drop(1)
            }
        } else {
            val newSps = units.firstOrNull { H264.type(frame.data, it) == H264.NAL_SPS }?.let { H264.bytes(frame.data, it) }
            val newPps = units.firstOrNull { H264.type(frame.data, it) == H264.NAL_PPS }?.let { H264.bytes(frame.data, it) }
            // SPS/PPS that differ from the codec's: (re)configure. An IDR
            // without them after a teardown reuses the last ones seen.
            val newParams = if (newSps != null && newPps != null) newSps to newPps else null
            val lastParams = sps?.let { s -> pps?.let { p -> s to p } }
            if (newParams != null &&
                !(newParams.first.contentEquals(sps) && newParams.second.contentEquals(pps))
            ) {
                configure(newParams.first, newParams.second)
            } else if (codec == null && lastParams != null) {
                configure(lastParams.first, lastParams.second)
            }
            if (codec == null) {
                // No parameter sets yet (or configure failed): nothing to decode with.
                waitForKeyframe()
                return drop(1)
            }
            waitingForKeyframe = false
            // A frame submit has dropped since this one was queued leaves a
            // hole ahead: the stream still wants the next IDR.
            needsKeyframe = gapGeneration.get() != frame.gap
        }
        inputQueue.addLast(frame)
        feed()
    }

    private fun configure(
        newSps: ByteArray,
        newPps: ByteArray,
    ) {
        releaseCodec()
        val size = H264.spsSize(newSps)
        val (w, h) = size ?: (1920 to 1088)
        val format = MediaFormat.createVideoFormat(MIME, w, h)
        format.setByteBuffer("csd-0", ByteBuffer.wrap(H264.START_CODE + newSps))
        format.setByteBuffer("csd-1", ByteBuffer.wrap(H264.START_CODE + newPps))
        format.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, maxOf(w * h * 3 / 2, 256 * 1024))
        var created: MediaCodec? = null
        try {
            val c = MediaCodec.createDecoderByType(MIME)
            created = c
            c.setCallback(callback, handler)
            c.configure(format, surface, null, 0)
            c.start()
            codec = c
            codecHasSurface = surface != null
            applyScalingMode()
            sps = newSps
            pps = newPps
            Log.i(
                TAG,
                "[mob_webrtc] video $viewId: ${c.name} configured ${w}x$h (sps ${size != null}), " +
                    "surface=${surface != null}",
            )
        } catch (e: IOException) {
            created?.release()
            fail("configure", e)
        } catch (e: IllegalStateException) {
            created?.release()
            fail("configure", e)
        } catch (e: IllegalArgumentException) {
            created?.release()
            fail("configure", e)
        }
    }

    private fun releaseCodec() {
        val c = codec ?: return
        codec = null
        codecHasSurface = false
        drop(inputQueue.size)
        inputQueue.clear()
        freeInputs.clear()
        framesDropped.addAndGet(inCodec.toLong())
        inCodec = 0
        try {
            c.stop()
        } catch (e: IllegalStateException) {
            Log.w(TAG, "[mob_webrtc] video $viewId: stop: $e")
        }
        c.release()
    }

    private fun onCover(cover: Boolean) {
        if (cover == this.cover) return
        this.cover = cover
        applyScalingMode()
    }

    // MediaCodec resets the scaling mode on configure and on output changes,
    // so this runs after each (and after a surface switch). Callbacks share
    // this thread, so it lands before the next picture is released.
    private fun applyScalingMode() {
        val c = codec ?: return
        val mode =
            if (cover) {
                MediaCodec.VIDEO_SCALING_MODE_SCALE_TO_FIT_WITH_CROPPING
            } else {
                MediaCodec.VIDEO_SCALING_MODE_SCALE_TO_FIT
            }
        try {
            c.setVideoScalingMode(mode)
        } catch (e: IllegalStateException) {
            Log.w(TAG, "[mob_webrtc] video $viewId: setVideoScalingMode: $e")
        }
    }

    private fun fail(
        where: String,
        e: Exception,
    ) {
        decodeErrors.incrementAndGet()
        lastError = "$where: ${e.javaClass.simpleName}: ${e.message}"
        Log.w(TAG, "[mob_webrtc] video $viewId: $lastError")
        releaseCodec()
        waitForKeyframe()
    }

    private fun feed() {
        val c = codec ?: return
        while (inputQueue.isNotEmpty() && freeInputs.isNotEmpty()) {
            val frame = inputQueue.removeFirst()
            val index = freeInputs.removeFirst()
            pending.decrementAndGet()
            try {
                val buf = c.getInputBuffer(index) ?: throw IllegalStateException("no input buffer $index")
                if (frame.data.size > buf.capacity()) {
                    throw IllegalArgumentException("access unit of ${frame.data.size} bytes > input buffer ${buf.capacity()}")
                }
                buf.clear()
                buf.put(frame.data)
                c.queueInputBuffer(index, 0, frame.data.size, frame.ptsUs, 0)
                inCodec++
            } catch (e: IllegalStateException) {
                framesDropped.incrementAndGet()
                return fail("queueInputBuffer", e)
            } catch (e: IllegalArgumentException) {
                framesDropped.incrementAndGet()
                return fail("queueInputBuffer", e)
            }
        }
    }

    private fun onSurface(newSurface: Surface?) {
        if (newSurface === surface) return
        surface = newSurface
        val c = codec ?: return
        if (newSurface != null && codecHasSurface) {
            try {
                c.setOutputSurface(newSurface)
                applyScalingMode()
                return
            } catch (e: IllegalArgumentException) {
                Log.i(TAG, "[mob_webrtc] video $viewId: setOutputSurface refused ($e), reconfiguring")
            } catch (e: IllegalStateException) {
                Log.i(TAG, "[mob_webrtc] video $viewId: setOutputSurface refused ($e), reconfiguring")
            }
        }
        // Reference frames die with the codec: rebuild at the next IDR.
        releaseCodec()
        waitForKeyframe()
    }

    private val callback =
        object : MediaCodec.Callback() {
            override fun onInputBufferAvailable(
                c: MediaCodec,
                index: Int,
            ) {
                if (c !== codec) return
                freeInputs.addLast(index)
                feed()
            }

            override fun onOutputBufferAvailable(
                c: MediaCodec,
                index: Int,
                info: MediaCodec.BufferInfo,
            ) {
                if (c !== codec) return
                val picture = info.flags and (MediaCodec.BUFFER_FLAG_CODEC_CONFIG or MediaCodec.BUFFER_FLAG_END_OF_STREAM) == 0
                try {
                    c.releaseOutputBuffer(index, picture && codecHasSurface)
                } catch (e: IllegalStateException) {
                    return fail("releaseOutputBuffer", e)
                }
                if (picture) {
                    framesDecoded.incrementAndGet()
                    if (inCodec > 0) inCodec--
                }
            }

            override fun onError(
                c: MediaCodec,
                e: MediaCodec.CodecException,
            ) {
                if (c !== codec) return
                fail("decode", e)
            }

            override fun onOutputFormatChanged(
                c: MediaCodec,
                format: MediaFormat,
            ) {
                if (c !== codec) return
                applyScalingMode()
                val w = cropped(format, "crop-left", "crop-right", MediaFormat.KEY_WIDTH)
                val h = cropped(format, "crop-top", "crop-bottom", MediaFormat.KEY_HEIGHT)
                if (w != width || h != height) {
                    width = w
                    height = h
                    Log.i(TAG, "[mob_webrtc] video $viewId: output ${w}x$h")
                    MobWebrtcVideoBridge.videoSizeChanged(viewId, w, h)
                }
            }
        }

    private fun cropped(
        format: MediaFormat,
        lo: String,
        hi: String,
        full: String,
    ): Int =
        if (format.containsKey(lo) && format.containsKey(hi)) {
            format.getInteger(hi) - format.getInteger(lo) + 1
        } else {
            format.getInteger(full)
        }
}

/** Annex-B access-unit parsing: NAL boundaries, types, SPS picture size. */
internal object H264 {
    const val NAL_IDR = 5
    const val NAL_SPS = 7
    const val NAL_PPS = 8
    val START_CODE = byteArrayOf(0, 0, 0, 1)

    /** (offset, length) of each NAL unit's payload, start codes stripped. */
    fun nalUnits(au: ByteArray): List<IntRange> {
        val starts = ArrayList<Int>()
        var i = 0
        while (i + 2 < au.size) {
            if (au[i].toInt() == 0 && au[i + 1].toInt() == 0 && au[i + 2].toInt() == 1) {
                starts.add(i + 3)
                i += 3
            } else {
                i++
            }
        }
        return starts.mapIndexed { n, start ->
            var end = if (n + 1 < starts.size) starts[n + 1] - 3 else au.size
            // A 4-byte start code's leading zero (and trailing_zero_8bits).
            while (end > start && au[end - 1].toInt() == 0) end--
            start until end
        }
    }

    fun type(
        au: ByteArray,
        nal: IntRange,
    ): Int = if (nal.isEmpty()) -1 else au[nal.first].toInt() and 0x1f

    fun bytes(
        au: ByteArray,
        nal: IntRange,
    ): ByteArray = au.copyOfRange(nal.first, nal.last + 1)

    /** Cropped picture size from an SPS NAL (header byte included), or null. */
    fun spsSize(sps: ByteArray): Pair<Int, Int>? =
        try {
            parseSps(Bits(unescape(sps)))
        } catch (_: IndexOutOfBoundsException) {
            null
        }

    // Emulation-prevention bytes out: 00 00 03 → 00 00.
    private fun unescape(nal: ByteArray): ByteArray {
        val out = java.io.ByteArrayOutputStream(nal.size)
        var zeros = 0
        for (b in nal) {
            val v = b.toInt() and 0xff
            if (zeros >= 2 && v == 3) {
                zeros = 0
                continue
            }
            zeros = if (v == 0) zeros + 1 else 0
            out.write(v)
        }
        return out.toByteArray()
    }

    private class Bits(
        private val data: ByteArray,
    ) {
        private var pos = 0

        fun u(n: Int): Int {
            var v = 0
            repeat(n) {
                val bit = (data[pos ushr 3].toInt() ushr (7 - (pos and 7))) and 1
                v = (v shl 1) or bit
                pos++
            }
            return v
        }

        fun ue(): Int {
            var zeros = 0
            while (u(1) == 0) zeros++
            return ((1 shl zeros) - 1) + u(zeros)
        }

        fun se(): Int {
            val k = ue()
            return if (k and 1 == 1) (k + 1) / 2 else -(k / 2)
        }
    }

    // ITU-T H.264 7.3.2.1.1, up to frame_cropping.
    private fun parseSps(b: Bits): Pair<Int, Int> {
        b.u(8) // NAL header
        val profile = b.u(8)
        b.u(16) // constraint flags, level_idc
        b.ue() // seq_parameter_set_id
        var chromaFormat = 1
        if (profile in setOf(100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135)) {
            chromaFormat = b.ue()
            if (chromaFormat == 3) b.u(1) // separate_colour_plane_flag
            b.ue() // bit_depth_luma_minus8
            b.ue() // bit_depth_chroma_minus8
            b.u(1) // qpprime_y_zero_transform_bypass_flag
            if (b.u(1) == 1) {
                repeat(if (chromaFormat == 3) 12 else 8) { list ->
                    if (b.u(1) == 1) skipScalingList(b, if (list < 6) 16 else 64)
                }
            }
        }
        b.ue() // log2_max_frame_num_minus4
        when (b.ue()) {
            0 -> b.ue() // log2_max_pic_order_cnt_lsb_minus4
            1 -> {
                b.u(1)
                b.se()
                b.se()
                repeat(b.ue()) { b.se() }
            }
        }
        b.ue() // max_num_ref_frames
        b.u(1) // gaps_in_frame_num_value_allowed_flag
        val widthMbs = b.ue() + 1
        val heightMapUnits = b.ue() + 1
        val frameMbsOnly = b.u(1)
        if (frameMbsOnly == 0) b.u(1) // mb_adaptive_frame_field_flag
        b.u(1) // direct_8x8_inference_flag
        var width = widthMbs * 16
        var height = (2 - frameMbsOnly) * heightMapUnits * 16
        if (b.u(1) == 1) {
            val left = b.ue()
            val right = b.ue()
            val top = b.ue()
            val bottom = b.ue()
            val cropX = if (chromaFormat == 1 || chromaFormat == 2) 2 else 1
            val cropY = (if (chromaFormat == 1) 2 else 1) * (2 - frameMbsOnly)
            width -= (left + right) * cropX
            height -= (top + bottom) * cropY
        }
        return width to height
    }

    private fun skipScalingList(
        b: Bits,
        size: Int,
    ) {
        var last = 8
        var next = 8
        repeat(size) {
            if (next != 0) next = (last + b.se() + 256) % 256
            if (next != 0) last = next
        }
    }
}

// ── The view ───────────────────────────────────────────────────────────────

/**
 * The generated registration's factory: mob_dev calls it with the props and
 * the host's native event sender (typed in the host package, hence `Any?`).
 * The view sends no events.
 */
@Composable
fun MobWebrtcVideoView(
    props: Map<String, Any?>,
    @Suppress("UNUSED_PARAMETER") send: Any?,
) {
    MobWebrtcVideoView(props)
}

@Composable
fun MobWebrtcVideoView(props: Map<String, Any?>) {
    val viewId = props["view_id"] as? String ?: return
    val w = (props["width"] as? Number)?.toFloat() ?: 320f
    val h = (props["height"] as? Number)?.toFloat() ?: 240f
    val cover = props["fit"] == "cover"
    // clipToBounds: a SurfaceView otherwise draws past its declared bounds.
    Box(modifier = Modifier.size(w.dp, h.dp).clipToBounds()) {
        key(viewId) {
            AndroidView(
                factory = { ctx -> VideoSurfaceLayout(ctx, viewId) },
                modifier = Modifier.fillMaxSize(),
                update = { it.cover = cover },
            )
        }
    }
}

/**
 * A black box with the decoder's SurfaceView in it: centred at the decoded
 * picture's aspect ratio (fit), or with [cover] filling the box while the
 * decoder crops the picture to it. The surface never outgrows the box: a
 * SurfaceView's compositor surface isn't cropped by its parents' clipping.
 */
internal class VideoSurfaceLayout(
    context: Context,
    private val viewId: String,
) : FrameLayout(context),
    SurfaceHolder.Callback {
    private val surfaceView = SurfaceView(context)
    private var videoWidth = 0
    private var videoHeight = 0

    // Fit "cover": the surface fills the box and the decoder crops the
    // picture. Read by the bridge when it makes a decoder for this view.
    @Volatile var cover = false
        set(value) {
            if (value == field) return
            field = value
            MobWebrtcVideoBridge.coverChanged(viewId, this)
            requestLayout()
        }

    private var loggedBounds = ""

    init {
        setBackgroundColor(android.graphics.Color.BLACK)
        surfaceView.holder.addCallback(this)
        addView(surfaceView)
    }

    fun setVideoSize(
        width: Int,
        height: Int,
    ) {
        if (width == videoWidth && height == videoHeight) return
        videoWidth = width
        videoHeight = height
        requestLayout()
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        MobWebrtcVideoBridge.viewAttached(viewId, this)
    }

    override fun onDetachedFromWindow() {
        MobWebrtcVideoBridge.viewDetached(viewId, this)
        super.onDetachedFromWindow()
    }

    override fun onMeasure(
        widthMeasureSpec: Int,
        heightMeasureSpec: Int,
    ) {
        val boxW = View.MeasureSpec.getSize(widthMeasureSpec)
        val boxH = View.MeasureSpec.getSize(heightMeasureSpec)
        setMeasuredDimension(boxW, boxH)
        var w = boxW
        var h = boxH
        if (!cover && videoWidth > 0 && videoHeight > 0) {
            if (boxW.toLong() * videoHeight > boxH.toLong() * videoWidth) {
                w = (boxH.toLong() * videoWidth / videoHeight).toInt()
            } else {
                h = (boxW.toLong() * videoHeight / videoWidth).toInt()
            }
        }
        surfaceView.measure(
            View.MeasureSpec.makeMeasureSpec(w, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(h, View.MeasureSpec.EXACTLY),
        )
    }

    override fun onLayout(
        changed: Boolean,
        left: Int,
        top: Int,
        right: Int,
        bottom: Int,
    ) {
        val w = surfaceView.measuredWidth
        val h = surfaceView.measuredHeight
        val x = (right - left - w) / 2
        val y = (bottom - top - h) / 2
        surfaceView.layout(x, y, x + w, y + h)
        // Android native views get no element frames in Mob's tree yet
        // (MOB-534): log where the picture landed, in screen pixels.
        val loc = IntArray(2)
        surfaceView.getLocationOnScreen(loc)
        val bounds = "${loc[0]},${loc[1]} ${w}x$h"
        if (bounds != loggedBounds) {
            loggedBounds = bounds
            Log.i(TAG, "[mob_webrtc] video $viewId: surface at $bounds px")
        }
    }

    override fun surfaceCreated(holder: SurfaceHolder) {
        MobWebrtcVideoBridge.surfaceChanged(viewId, holder.surface)
    }

    override fun surfaceChanged(
        holder: SurfaceHolder,
        format: Int,
        width: Int,
        height: Int,
    ) {
        MobWebrtcVideoBridge.surfaceChanged(viewId, holder.surface)
    }

    override fun surfaceDestroyed(holder: SurfaceHolder) {
        MobWebrtcVideoBridge.surfaceChanged(viewId, null)
    }
}
