package com.suyiiyii.live_record

import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaCodec
import android.media.MediaFormat
import android.media.MediaMuxer
import android.media.MediaRecorder
import android.util.Log
import java.io.File
import java.nio.ByteBuffer

/** Opus frames from the phone microphone's encoder cut into self-contained Ogg files whose length depends on the app
 *  state, named by the wall time of their first frame. Strictly phone-mic only: BLE/D3200 recorders own their own
 *  independent links and never tag or mutate Slicer pieces. */
class Slicer(private val dir: File, @Volatile var fgS: Int, @Volatile var bgS: Int, @Volatile var offS: Int,
             private val ble: Boolean = false, private val am: AudioManager? = null, private val device: String = "phone",
             private val onPieceStart: ((Long) -> Unit)? = null,
             private val onPieceHandoff: ((() -> File) -> Unit)? = null,
             val captureGainDb: Int = CAPTURE_GAIN_DB,
             val requestedAudioSource: String = "MIC",
             val opusBitrateBps: Int = DEFAULT_OPUS_BITRATE_BPS,
             private val onCaptureReady: (() -> Unit)? = null) {
    private val events = DeviceLog.channel()
    @Volatile var actualAudioSource: String = requestedAudioSource
        private set
    val activeCapture: ActiveCaptureParams
        get() = ActiveCaptureParams(captureGainDb, actualAudioSource, opusBitrateBps)
    @Volatile var foreground = true
    @Volatile var screenOff = false
    @Volatile private var running = false
    @Volatile var files = 0
    @Volatile var error: String? = null
    /** Wall-clock start (ms) of the currently open, unflushed `.part` piece (0 when no piece is open). */
    @Volatile var activePieceStartMs: Long = 0L
    @Volatile private var sealRequested = false
    private var thread: Thread? = null
    private val sr = 16000
    val input = MicInput(sr)

    /** Seals the currently open `.part` file on the next frame boundary without stopping recording. */
    fun requestSeal() { sealRequested = true }

    // the piece being written; only the slicer thread touches these
    private var format: MediaFormat? = null
    private var muxer: MediaMuxer? = null
    private var track = 0
    private var part: File? = null
    private var fileStartUs = 0L
    private var fileSlice = 0

    fun sliceS() = if (screenOff) offS else if (foreground) fgS else bgS

    fun start() {
        android.util.Log.i("live-record", "slicer start fg=$fgS bg=$bgS off=$offS ble=$ble")
        running = true
        if (!ble) thread = Thread {
            try { micLoop() } catch (e: Exception) {
                error = if (dir.usableSpace < 1_000_000 || e.message?.contains("ENOSPC") == true) "storageFull" else e.toString()
            }
        }.also { it.start() }
    }

    fun stop() { android.util.Log.i("live-record", "slicer stop"); running = false; thread?.join(5000) }

    /** One Opus packet at `ptsUs` after `wallMs`: rotates at a frame boundary when the slice length is up, or the
     *  length now is shorter and the piece is already that long (the app came to the front, a page started watching),
     *  as on iOS. */
    private fun write(buf: ByteBuffer, offset: Int, size: Int, flags: Int, wallMs: Long, ptsUs: Long) {
        val state = sliceS()
        if (muxer != null && (sealRequested || ptsUs - fileStartUs >= fileSlice * 1_000_000L ||
                (state < fileSlice && ptsUs - fileStartUs >= state * 1_000_000L))) {
            sealRequested = false
            closeFile()
        }
        if (muxer == null) {
            val pieceStart = wallMs + ptsUs / 1000
            part = File(dir, piecePartName(pieceStart, captureGainDb))
            muxer = MediaMuxer(part!!.path, MediaMuxer.OutputFormat.MUXER_OUTPUT_OGG).also {
                track = it.addTrack(format!!)
                it.start()
            }
            activePieceStartMs = pieceStart
            onPieceStart?.invoke(pieceStart)
            fileStartUs = ptsUs
            fileSlice = state
        }
        muxer!!.writeSampleData(track, buf, MediaCodec.BufferInfo().apply { set(offset, size, ptsUs - fileStartUs, flags) })
    }

    private fun closeFile() {
        muxer?.let { it.stop(); it.release() }
        muxer = null
        val closing = part
        part = null
        if (closing != null) {
            val handoff = onPieceHandoff
            if (handoff != null) {
                handoff {
                    activePieceStartMs = 0L
                    publishPiece(closing)
                }
            } else {
                activePieceStartMs = 0L
                publishPiece(closing)
            }
            files++
        } else {
            activePieceStartMs = 0L
            onPieceStart?.invoke(0L)
        }
    }

    // What the server's timeline says of this recording, as device-log events of the phone's audio
    // name: why it heard nothing (mic_lost, its reason, then mic_back), and when the phone played media aloud (media_on/off)
    private var lost: String? = null  // the mic_lost sent, until its mic_back; the slicer thread's
    private var aloud = false         // media_on sent, until its media_off

    /** Since Android 10 the system silences a recording while a call or another app holds the microphone (the app gets
     *  zeros, no error): its recording configuration says so. Media counts as aloud while something plays and no
     *  headphones are connected; a Bluetooth or BLE speaker counts as headphones (no telling them apart: leaving media
     *  unmarked costs less than marking people as media). This app's own 收听 counts as media (isMusicActive cannot
     *  tell whose): only a note for the summary's model. */
    private fun watch(rec: AudioRecord) {
        val am = am ?: return
        if (rec.activeRecordingConfiguration?.isClientSilenced == true) {
            if (lost == null) {
                val call = am.mode == AudioManager.MODE_IN_CALL || am.mode == AudioManager.MODE_IN_COMMUNICATION
                lost = if (call) "call" else "other_app"  // Android names no app
                events.app(device, "mic_lost", "手机麦克风没在录：${if (call) "通话中" else "麦克风被其他 App 占用"}", "warn", mapOf("reason" to lost))
            }
            return  // not media meanwhile: a call plays on the receiver
        } else if (lost != null) {
            lost = null
            events.app(device, "mic_back", "手机麦克风接着录了")
        }
        val now = am.isMusicActive && am.getDevices(AudioManager.GET_DEVICES_OUTPUTS).none { it.type in QUIET }
        if (now != aloud) {
            aloud = now
            events.app(device, if (now) "media_on" else "media_off", if (now) "手机在外放音乐或视频" else "手机停止外放")
        }
    }

    companion object {
        /** Phone-mic piece part file name: never carries an `@<hardware>` tag. */
        internal fun piecePartName(pieceStart: Long, captureGainDb: Int = CAPTURE_GAIN_DB): String =
            "$pieceStart${if (captureGainDb != 0) "_g$captureGainDb" else ""}.part"

        internal fun publishPiece(part: File, move: (File, File) -> Unit = { from, to ->
            java.nio.file.Files.move(from.toPath(), to.toPath())
        }): File {
            if (part.length() == 0L) throw java.io.IOException("Empty recording. Check free space and restart recording.")
            val target = File(part.parentFile, part.nameWithoutExtension + ".ogg")
            move(part, target)
            return target
        }

        /** Default microphone gain (0 dB); server-configured `phone_gain_db` is snapshotted per recording start. */
        const val CAPTURE_GAIN_DB = 0
        const val SOURCE = MediaRecorder.AudioSource.MIC
        const val DEFAULT_OPUS_BITRATE_BPS = 24000
        internal fun resolveAudioSource(name: String): Int = when (name) {
            "VOICE_RECOGNITION" -> MediaRecorder.AudioSource.VOICE_RECOGNITION
            "UNPROCESSED" -> MediaRecorder.AudioSource.UNPROCESSED
            else -> MediaRecorder.AudioSource.MIC
        }
        private val QUIET = setOf(AudioDeviceInfo.TYPE_WIRED_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADPHONES, AudioDeviceInfo.TYPE_BLUETOOTH_A2DP,
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO, AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_BLE_HEADSET,
            AudioDeviceInfo.TYPE_BLE_SPEAKER, AudioDeviceInfo.TYPE_HEARING_AID)
    }

    private fun micLoop() {
        val startWall = System.currentTimeMillis()
        val minBuf = AudioRecord.getMinBufferSize(sr, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val pcm = ByteArray(sr * 2 / 50)  // 20 ms
        val requestedCode = resolveAudioSource(requestedAudioSource)
        var rec: AudioRecord? = null
        var firstReadBytes = 0
        if (requestedCode != MediaRecorder.AudioSource.MIC) {
            var candidate: AudioRecord? = null
            try {
                candidate = AudioRecord(requestedCode, sr, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, minBuf * 4)
                if (candidate.state == AudioRecord.STATE_INITIALIZED) {
                    candidate.startRecording()
                    val first = candidate.read(pcm, 0, pcm.size)
                    if (first >= 0) {
                        rec = candidate
                        firstReadBytes = first
                        actualAudioSource = requestedAudioSource
                        candidate = null
                    }
                }
            } catch (_: Exception) {
            } finally {
                if (candidate != null) {
                    runCatching { candidate.stop() }
                    runCatching { candidate.release() }
                }
            }
        }
        if (rec == null) {
            actualAudioSource = "MIC"
            rec = AudioRecord(MediaRecorder.AudioSource.MIC, sr, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT, minBuf * 4)
            rec.startRecording()
        }
        val codec = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_AUDIO_OPUS)
        try {
            encode(rec, codec, startWall, pcm, firstReadBytes)
        } finally {
            try { muxer?.release() } finally { rec.release(); codec.release() }
        }
    }

    private fun encode(rec: AudioRecord, codec: MediaCodec, startWall: Long, pcm: ByteArray, initialBytes: Int) {
        codec.configure(MediaFormat.createAudioFormat(MediaFormat.MIMETYPE_AUDIO_OPUS, sr, 1).apply {
            setInteger(MediaFormat.KEY_BIT_RATE, opusBitrateBps)
            setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, sr * 2)  // one second of PCM
        }, null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
        codec.start()
        onCaptureReady?.invoke()
        events.appChanged(device, "capture", "采集：App 增益 $captureGainDb dB · 音源 $actualAudioSource · 码率 ${opusBitrateBps / 1000} kbps",
            mapOf("capture_gain_db" to captureGainDb, "audio_source" to actualAudioSource, "opus_bitrate_bps" to opusBitrateBps))
        // The encoder's own header says pre-skip 104: its 6.5 ms lookahead counted at 16 kHz, in a 48 kHz field
        // (AOSP C2SoftOpusEnc), and every piece repeated it, cutting 2.2 ms of real audio at each seam. The
        // encoder runs on across pieces, so only the run's first piece has the delay to skip: 6.5 ms = 312 at 48 kHz.
        val rest = Ble.opusFormat(0)
        format = Ble.opusFormat(312)
        var samples = 0L                  // fed to the encoder
        val info = MediaCodec.BufferInfo()
        var reads = 0

        fun drain(eos: Boolean) {
            while (true) {
                val i = codec.dequeueOutputBuffer(info, if (eos) 10000 else 0)
                if (i == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) continue
                if (i < 0) { if (eos && i == MediaCodec.INFO_TRY_AGAIN_LATER) continue else break }
                if (info.size > 0 && info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG == 0) {
                    write(codec.getOutputBuffer(i)!!, info.offset, info.size, info.flags, startWall, info.presentationTimeUs)
                    format = rest
                }
                codec.releaseOutputBuffer(i, false)
                if (info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM != 0) return
            }
        }

        fun feed(n: Int) {
            input.observe(pcm, n)
            CaptureUploadStore.applyPcmGain(pcm, n, captureGainDb)
            val i = codec.dequeueInputBuffer(100_000)
            if (i >= 0) {
                codec.getInputBuffer(i)!!.apply { clear(); put(pcm, 0, n) }
                codec.queueInputBuffer(i, 0, n, samples * 1_000_000L / sr, 0)
                samples += n / 2
            }
            drain(false)
        }

        if (initialBytes > 0) {
            reads++
            feed(initialBytes)
        }
        while (running) {
            val n = rec.read(pcm, 0, pcm.size)
            if (++reads % 100 == 0) watch(rec)  // every 2 s
            if (n <= 0) continue
            feed(n)
        }
        rec.stop()
        if (lost != null) { lost = null; events.app(device, "mic_back", "停止录音") }
        if (aloud) { aloud = false; events.app(device, "media_off", "停止录音，不再看手机外放") }
        val i = codec.dequeueInputBuffer(100_000)
        if (i >= 0) codec.queueInputBuffer(i, 0, 0, samples * 1_000_000L / sr, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
        drain(true)
        closeFile()
        codec.stop()
    }
}
