package com.reai.recordingcard

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlin.math.sqrt

/**
 * 摇一摇快速反馈检测桥（`com.reai.recordingcard/shake`）。
 *
 * 仅在 Activity 前台运行时监听加速度传感器；600ms 窗口内出现 >=2 次
 * 合成加速度 > 2.7g 峰值（冷却 2.5s）后触发 `onShake`。
 */
class ShakeDetectorBridge(context: Context) : SensorEventListener {
    companion object {
        private const val CHANNEL_NAME = "com.reai.recordingcard/shake"
        private const val G_THRESHOLD = 2.7f
        private const val MIN_PEAK_GAP_MS = 140L
        private const val WINDOW_MS = 600L
        private const val COOLDOWN_MS = 2500L
    }

    private val sensorManager = context.getSystemService(Context.SENSOR_SERVICE) as? SensorManager
    private val accelerometer: Sensor? = sensorManager?.getDefaultSensor(Sensor.TYPE_ACCELEROMETER)
    private val mainHandler = Handler(Looper.getMainLooper())
    private var channel: MethodChannel? = null
    private var enabled = false
    private var registered = false
    private var isResumed = true
    private var lastPeakMs = 0L
    private var lastShakeMs = 0L
    private val peakTimes = ArrayDeque<Long>()

    fun register(messenger: BinaryMessenger) {
        val ch = MethodChannel(messenger, CHANNEL_NAME)
        ch.setMethodCallHandler { call, result -> handle(call, result) }
        channel = ch
    }

    fun onResume() {
        isResumed = true
        if (enabled) startSensor()
    }

    fun onPause() {
        isResumed = false
        stopSensor()
    }

    fun destroy() {
        enabled = false
        stopSensor()
        channel?.setMethodCallHandler(null)
        channel = null
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "start" -> {
                enabled = true
                if (isResumed) startSensor()
                result.success(accelerometer != null)
            }
            "stop" -> {
                enabled = false
                stopSensor()
                result.success(true)
            }
            else -> result.notImplemented()
        }
    }

    private fun startSensor() {
        val mgr = sensorManager ?: return
        val sensor = accelerometer ?: return
        if (registered) return
        peakTimes.clear()
        registered = mgr.registerListener(this, sensor, SensorManager.SENSOR_DELAY_UI)
    }

    private fun stopSensor() {
        if (!registered) return
        sensorManager?.unregisterListener(this)
        registered = false
        peakTimes.clear()
    }

    override fun onSensorChanged(event: SensorEvent?) {
        if (!enabled || event == null || event.sensor.type != Sensor.TYPE_ACCELEROMETER) return
        val gx = event.values[0] / SensorManager.GRAVITY_EARTH
        val gy = event.values[1] / SensorManager.GRAVITY_EARTH
        val gz = event.values[2] / SensorManager.GRAVITY_EARTH
        val gForce = sqrt(gx * gx + gy * gy + gz * gz)
        if (gForce <= G_THRESHOLD) return

        val now = SystemClock.uptimeMillis()
        if (now - lastPeakMs < MIN_PEAK_GAP_MS) return
        lastPeakMs = now

        while (peakTimes.isNotEmpty() && now - peakTimes.first() > WINDOW_MS) {
            peakTimes.removeFirst()
        }
        peakTimes.addLast(now)

        if (peakTimes.size >= 2 && now - lastShakeMs >= COOLDOWN_MS) {
            lastShakeMs = now
            peakTimes.clear()
            mainHandler.post {
                channel?.invokeMethod("onShake", null)
            }
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) {}
}
