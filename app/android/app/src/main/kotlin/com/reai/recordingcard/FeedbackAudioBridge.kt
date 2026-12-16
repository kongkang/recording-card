package com.reai.recordingcard

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.SystemClock
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.RandomAccessFile
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import kotlin.math.abs
import kotlin.math.max

/**
 * 反馈长语音采集桥（`com.reai.recordingcard/feedback_audio`）。
 *
 * 独立于硬件保底录音通道 `phone_mic`，直接将 16kHz / 16-bit / 单声道 PCM
 * 流式写入 `.wav` 文件（最长 5 分钟），停止时回写 RIFF/data 头长度。
 */
class FeedbackAudioBridge(private val activity: Activity) {
    companion object {
        private const val CHANNEL_NAME = "com.reai.recordingcard/feedback_audio"
        private const val PREFS_NAME = "rc_feedback_audio_prefs"
        private const val KEY_MIC_REQUESTED = "mic_perm_requested"
        const val REQ_FEEDBACK_AUDIO_PERM = 4096
        private const val SAMPLE_RATE = 16000
        private const val CHANNEL_CONFIG = AudioFormat.CHANNEL_IN_MONO
        private const val AUDIO_FORMAT = AudioFormat.ENCODING_PCM_16BIT
        private const val CHUNK_SAMPLES = 1600 // 100ms @ 16kHz
        private const val MAX_DURATION_MS = 300_000L
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private val running = AtomicBoolean(false)
    private var channel: MethodChannel? = null
    private var pendingPermResult: MethodChannel.Result? = null
    private var audioRecord: AudioRecord? = null
    private var captureThread: Thread? = null
    private var currentFile: File? = null
    private var startedAtMs: Long = 0L

    fun register(messenger: BinaryMessenger) {
        val ch = MethodChannel(messenger, CHANNEL_NAME)
        ch.setMethodCallHandler { call, result -> handle(call, result) }
        channel = ch
    }

    fun onRequestPermissionsResult(requestCode: Int, grantResults: IntArray): Boolean {
        if (requestCode != REQ_FEEDBACK_AUDIO_PERM) return false
        val pending = pendingPermResult
        pendingPermResult = null
        if (pending != null) {
            val granted = ContextCompat.checkSelfPermission(activity, Manifest.permission.RECORD_AUDIO) ==
                PackageManager.PERMISSION_GRANTED ||
                (grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED)
            pending.success(if (granted) "granted" else "denied")
        }
        return true
    }

    fun destroy() {
        stopInternal(deleteFile = true)
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "checkPermission" -> result.success(checkPermission())
            "requestPermission" -> requestPermission(result)
            "start" -> {
                val path = call.argument<String>("path")
                try {
                    val outPath = startCapture(path)
                    result.success(outPath)
                } catch (t: Throwable) {
                    result.error(
                        "feedback_audio_start_failed",
                        t.message ?: "无法启动反馈语音录制",
                        null,
                    )
                }
            }
            "stop" -> result.success(stopCapture())
            "cancel" -> {
                stopInternal(deleteFile = true)
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun checkPermission(): String {
        if (ContextCompat.checkSelfPermission(activity, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            return "granted"
        }
        val prefs = activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
        val requested = prefs.getBoolean(KEY_MIC_REQUESTED, false)
        val rationale = ActivityCompat.shouldShowRequestPermissionRationale(
            activity,
            Manifest.permission.RECORD_AUDIO,
        )
        return if (!requested || rationale) "notDetermined" else "denied"
    }

    private fun requestPermission(result: MethodChannel.Result) {
        if (ContextCompat.checkSelfPermission(activity, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED
        ) {
            result.success("granted")
            return
        }
        if (pendingPermResult != null) {
            result.success(checkPermission())
            return
        }
        pendingPermResult = result
        activity.getSharedPreferences(PREFS_NAME, Context.MODE_PRIVATE)
            .edit()
            .putBoolean(KEY_MIC_REQUESTED, true)
            .apply()
        ActivityCompat.requestPermissions(
            activity,
            arrayOf(Manifest.permission.RECORD_AUDIO),
            REQ_FEEDBACK_AUDIO_PERM,
        )
    }

    @SuppressLint("MissingPermission")
    @Synchronized
    private fun startCapture(path: String?): String {
        if (ContextCompat.checkSelfPermission(activity, Manifest.permission.RECORD_AUDIO) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            throw IllegalStateException("未授予麦克风权限")
        }
        stopInternal(deleteFile = true)

        val target = if (!path.isNullOrBlank()) {
            File(path)
        } else {
            File(activity.cacheDir, "fb_voice_${System.currentTimeMillis()}.wav")
        }
        target.parentFile?.mkdirs()
        if (target.exists()) target.delete()

        val minBuf = AudioRecord.getMinBufferSize(SAMPLE_RATE, CHANNEL_CONFIG, AUDIO_FORMAT)
        if (minBuf <= 0) {
            throw IllegalStateException("设备不支持 16kHz 麦克风录制")
        }
        val bufBytes = max(minBuf * 2, CHUNK_SAMPLES * 4)
        val record = createAudioRecord(bufBytes)
            ?: throw IllegalStateException("麦克风初始化失败（可能被其他通话占用）")

        try {
            record.startRecording()
        } catch (t: Throwable) {
            runCatching { record.release() }
            throw IllegalStateException("启动麦克风失败：${t.message}", t)
        }
        if (record.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
            runCatching { record.release() }
            throw IllegalStateException("麦克风未能进入录音态")
        }

        val raf = RandomAccessFile(target, "rw")
        raf.write(ByteArray(44)) // reserve WAV header

        currentFile = target
        audioRecord = record
        startedAtMs = SystemClock.uptimeMillis()
        running.set(true)

        val worker = Thread({
            Process.setThreadPriority(Process.THREAD_PRIORITY_AUDIO)
            val shortBuf = ShortArray(CHUNK_SAMPLES)
            var dataBytes = 0L
            var maxEmitted = false
            try {
                while (running.get()) {
                    val n = record.read(shortBuf, 0, shortBuf.size)
                    if (n > 0) {
                        val bytes = ByteArray(n * 2)
                        ByteBuffer.wrap(bytes)
                            .order(ByteOrder.LITTLE_ENDIAN)
                            .asShortBuffer()
                            .put(shortBuf, 0, n)
                        raf.write(bytes)
                        dataBytes += bytes.size

                        var peak = 0
                        for (i in 0 until n) {
                            val a = abs(shortBuf[i].toInt())
                            if (a > peak) peak = a
                        }
                        val level = (peak / 18000.0).coerceIn(0.0, 1.0)
                        val durMs = (SystemClock.uptimeMillis() - startedAtMs).coerceAtLeast(0L)
                        mainHandler.post {
                            if (running.get()) {
                                channel?.invokeMethod(
                                    "onLevel",
                                    mapOf("level" to level, "durationMs" to durMs),
                                )
                            }
                        }
                        if (!maxEmitted && durMs >= MAX_DURATION_MS) {
                            maxEmitted = true
                            mainHandler.post {
                                channel?.invokeMethod("onMaxDuration", mapOf("durationMs" to durMs))
                            }
                            break
                        }
                    } else if (n < 0) {
                        break
                    }
                }
            } finally {
                runCatching {
                    writeWavHeader(raf, dataBytes)
                    raf.close()
                }
            }
        }, "rc-feedback-audio").apply {
            isDaemon = true
            start()
        }
        captureThread = worker
        return target.absolutePath
    }

    @Synchronized
    private fun stopCapture(): Map<String, Any>? {
        val durMs = (SystemClock.uptimeMillis() - startedAtMs).coerceAtLeast(0L)
        stopInternal(deleteFile = false)
        val file = currentFile ?: return null
        if (!file.exists()) return null
        return mapOf(
            "path" to file.absolutePath,
            "durationMs" to durMs,
            "bytes" to file.length(),
        )
    }

    private fun stopInternal(deleteFile: Boolean) {
        running.set(false)
        val rec = audioRecord
        audioRecord = null
        val t = captureThread
        captureThread = null
        if (rec != null) {
            runCatching {
                if (rec.recordingState == AudioRecord.RECORDSTATE_RECORDING) rec.stop()
            }
            runCatching { rec.release() }
        }
        if (t != null && t !== Thread.currentThread()) {
            runCatching { t.join(500) }
        }
        if (deleteFile) {
            currentFile?.delete()
            currentFile = null
        }
    }

    @SuppressLint("MissingPermission")
    private fun createAudioRecord(bufBytes: Int): AudioRecord? {
        val sources = intArrayOf(
            MediaRecorder.AudioSource.VOICE_RECOGNITION,
            MediaRecorder.AudioSource.MIC,
        )
        for (src in sources) {
            try {
                val cand = AudioRecord(src, SAMPLE_RATE, CHANNEL_CONFIG, AUDIO_FORMAT, bufBytes)
                if (cand.state == AudioRecord.STATE_INITIALIZED) return cand
                cand.release()
            } catch (_: Throwable) {}
        }
        return null
    }

    private fun writeWavHeader(raf: RandomAccessFile, dataBytes: Long) {
        val totalDataLen = 36L + dataBytes
        val byteRate = SAMPLE_RATE * 2L
        val hdr = ByteBuffer.allocate(44).order(ByteOrder.LITTLE_ENDIAN)
        hdr.put("RIFF".toByteArray(Charsets.US_ASCII))
        hdr.putInt(totalDataLen.toInt())
        hdr.put("WAVE".toByteArray(Charsets.US_ASCII))
        hdr.put("fmt ".toByteArray(Charsets.US_ASCII))
        hdr.putInt(16)
        hdr.putShort(1.toShort())
        hdr.putShort(1.toShort())
        hdr.putInt(SAMPLE_RATE)
        hdr.putInt(byteRate.toInt())
        hdr.putShort(2.toShort())
        hdr.putShort(16.toShort())
        hdr.put("data".toByteArray(Charsets.US_ASCII))
        hdr.putInt(dataBytes.toInt())
        raf.seek(0)
        raf.write(hdr.array())
    }
}
