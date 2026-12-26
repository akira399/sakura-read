package com.example.operit_flutter_project

import android.content.Context
import android.media.AudioAttributes
import android.media.MediaPlayer
import android.media.PlaybackParams
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel

/**
 * Native streaming audiobook player backed by Android [MediaPlayer].
 *
 * Integrates with [TtsPlaybackService] for foreground notification controls,
 * MediaSession lockscreen buttons, AudioFocus ducking, and Bluetooth headsets.
 */
class AudioStreamPlayer(
    private val context: Context,
    messenger: BinaryMessenger
) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var eventSink: EventChannel.EventSink? = null
    private var player: MediaPlayer? = null
    private var currentTitle: String = ""
    private var currentSubtitle: String = ""
    private var currentOverlayEnabled: Boolean = false
    private var currentSpeed: Float = 1.0f
    private var bufferedPercent: Int = 0
    private var ducked: Boolean = false
    private var pendingSeekMs: Int = 0
    private var currentState: String = "idle"

    @Volatile
    var isActive: Boolean = false
        private set

    @Volatile
    var isPlaying: Boolean = false
        private set

    private val ticker = object : Runnable {
        override fun run() {
            if (!isActive || player == null) return
            emitState()
            if (isPlaying || currentState == "loading") {
                mainHandler.postDelayed(this, 500L)
            }
        }
    }

    init {
        EventChannel(messenger, "sakuraread/audio_player_events")
            .setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    eventSink = events
                }

                override fun onCancel(arguments: Any?) {
                    eventSink = null
                }
            })

        MethodChannel(messenger, "sakuraread/audio_player")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "play" -> {
                        val url = call.argument<String>("url") ?: ""
                        val rawHeaders = call.argument<Map<*, *>>("headers") ?: emptyMap<Any, Any>()
                        val headers = linkedMapOf<String, String>()
                        for ((k, v) in rawHeaders) {
                            if (k != null && v != null) headers[k.toString()] = v.toString()
                        }
                        val title = call.argument<String>("title") ?: ""
                        val subtitle = call.argument<String>("subtitle") ?: ""
                        val startPosMs = call.argument<Int>("startPositionMs") ?: 0
                        val speed = (call.argument<Double>("speed") ?: 1.0).toFloat()
                        val overlay = call.argument<Boolean>("overlayEnabled") ?: false
                        play(url, headers, title, subtitle, startPosMs, speed, overlay)
                        result.success(null)
                    }
                    "pause" -> {
                        pause()
                        result.success(null)
                    }
                    "resume" -> {
                        resume()
                        result.success(null)
                    }
                    "seekTo" -> {
                        val ms = call.argument<Int>("positionMs") ?: 0
                        seekTo(ms)
                        result.success(null)
                    }
                    "setSpeed" -> {
                        val speed = (call.argument<Double>("speed") ?: 1.0).toFloat()
                        setSpeed(speed)
                        result.success(null)
                    }
                    "stop" -> {
                        stop()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun play(
        url: String,
        headers: Map<String, String>,
        title: String,
        subtitle: String,
        startPositionMs: Int,
        speed: Float,
        overlayEnabled: Boolean
    ) {
        if (url.isBlank()) {
            emitError("音频地址为空")
            return
        }
        releasePlayerOnly()
        currentTitle = title
        currentSubtitle = subtitle
        currentOverlayEnabled = overlayEnabled
        currentSpeed = speed.coerceIn(0.5f, 2.5f)
        pendingSeekMs = startPositionMs.coerceAtLeast(0)
        bufferedPercent = 0
        isActive = true
        isPlaying = false
        currentState = "loading"
        emitState()
        syncService("paused")

        try {
            val mp = MediaPlayer()
            player = mp
            mp.setAudioAttributes(
                AudioAttributes.Builder()
                    .setUsage(AudioAttributes.USAGE_MEDIA)
                    .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                    .build()
            )
            mp.setWakeMode(context, PowerManager.PARTIAL_WAKE_LOCK)
            val vol = if (ducked) 0.25f else 1.0f
            mp.setVolume(vol, vol)
            mp.setDataSource(context, Uri.parse(url), headers)

            mp.setOnBufferingUpdateListener { _, percent ->
                bufferedPercent = percent.coerceIn(0, 100)
            }
            mp.setOnPreparedListener { ready ->
                if (player !== ready) return@setOnPreparedListener
                if (pendingSeekMs > 0) {
                    try {
                        ready.seekTo(pendingSeekMs)
                    } catch (_: Throwable) {
                    }
                    pendingSeekMs = 0
                }
                applySpeed(ready, currentSpeed)
                ready.start()
                isPlaying = true
                currentState = "playing"
                syncService("playing")
                emitState()
                mainHandler.removeCallbacks(ticker)
                mainHandler.post(ticker)
            }
            mp.setOnCompletionListener { done ->
                if (player !== done) return@setOnCompletionListener
                isPlaying = false
                currentState = "completed"
                emitState()
                emitEvent(mapOf("event" to "completed"))
            }
            mp.setOnErrorListener { failed, what, extra ->
                if (player !== failed) return@setOnErrorListener true
                isPlaying = false
                currentState = "error"
                emitError("音频播放失败（code $what/$extra）")
                true
            }
            mp.prepareAsync()
            mainHandler.removeCallbacks(ticker)
            mainHandler.postDelayed(ticker, 500L)
        } catch (t: Throwable) {
            isPlaying = false
            currentState = "error"
            emitError("无法加载音频：${t.message ?: t.javaClass.simpleName}")
        }
    }

    private fun pause() {
        val mp = player ?: return
        try {
            if (mp.isPlaying) mp.pause()
        } catch (_: Throwable) {
        }
        isPlaying = false
        currentState = "paused"
        mainHandler.removeCallbacks(ticker)
        syncService("paused")
        emitState()
    }

    private fun resume() {
        val mp = player ?: return
        try {
            mp.start()
            applySpeed(mp, currentSpeed)
            isPlaying = true
            currentState = "playing"
            syncService("playing")
            emitState()
            mainHandler.removeCallbacks(ticker)
            mainHandler.post(ticker)
        } catch (t: Throwable) {
            emitError("恢复播放失败：${t.message ?: t.javaClass.simpleName}")
        }
    }

    private fun seekTo(ms: Int) {
        val mp = player ?: return
        try {
            val dur = mp.duration.coerceAtLeast(0)
            val target = if (dur > 0) ms.coerceIn(0, dur) else ms.coerceAtLeast(0)
            mp.seekTo(target)
            emitState()
        } catch (_: Throwable) {
        }
    }

    private fun setSpeed(speed: Float) {
        currentSpeed = speed.coerceIn(0.5f, 2.5f)
        player?.let { applySpeed(it, currentSpeed) }
        emitState()
    }

    private fun applySpeed(mp: MediaPlayer, speed: Float) {
        try {
            val params: PlaybackParams = mp.playbackParams
            params.speed = speed
            if (isPlaying || mp.isPlaying) {
                mp.playbackParams = params
            } else {
                // On some Android builds assigning playbackParams starts playback; restore pause state.
                mp.playbackParams = params
                mp.pause()
            }
        } catch (_: Throwable) {
        }
    }

    fun stop() {
        isActive = false
        isPlaying = false
        currentState = "idle"
        mainHandler.removeCallbacks(ticker)
        releasePlayerOnly()
        syncService("stopped")
        emitState()
    }

    fun release() {
        stop()
        eventSink = null
    }

    fun setDucked(ducked: Boolean) {
        this.ducked = ducked
        val vol = if (ducked) 0.25f else 1.0f
        try {
            player?.setVolume(vol, vol)
        } catch (_: Throwable) {
        }
    }

    /**
     * Intercept notification/Bluetooth media commands while an audiobook is active.
     */
    fun handleMediaCommand(cmd: String): Boolean {
        if (!isActive) return false
        mainHandler.post {
            when (cmd) {
                "toggle" -> if (isPlaying) pause() else resume()
                "pause" -> pause()
                "play" -> resume()
                "stop" -> {
                    stop()
                    emitEvent(mapOf("event" to "command", "command" to "stop"))
                }
                "next", "prev" -> emitEvent(mapOf("event" to "command", "command" to cmd))
            }
        }
        return true
    }

    private fun releasePlayerOnly() {
        val old = player
        player = null
        if (old != null) {
            try {
                old.stop()
            } catch (_: Throwable) {
            }
            try {
                old.reset()
            } catch (_: Throwable) {
            }
            try {
                old.release()
            } catch (_: Throwable) {
            }
        }
    }

    private fun syncService(state: String) {
        try {
            val progress = formatProgress()
            TtsPlaybackService.syncState(
                context = context,
                state = state,
                title = currentTitle.ifBlank { "有声书" },
                subtitle = currentSubtitle,
                progress = progress,
                overlayEnabled = currentOverlayEnabled
            )
        } catch (_: Throwable) {
        }
    }

    private fun formatProgress(): String {
        val mp = player ?: return ""
        return try {
            val pos = (mp.currentPosition.coerceAtLeast(0)) / 1000
            val dur = (mp.duration.coerceAtLeast(0)) / 1000
            if (dur <= 0) "${formatTime(pos)}" else "${formatTime(pos)} / ${formatTime(dur)}"
        } catch (_: Throwable) {
            ""
        }
    }

    private fun formatTime(sec: Int): String {
        val m = sec / 60
        val s = sec % 60
        return "%02d:%02d".format(m, s)
    }

    private fun emitState() {
        val mp = player
        val posMs = try {
            mp?.currentPosition?.coerceAtLeast(0) ?: 0
        } catch (_: Throwable) {
            0
        }
        val durMs = try {
            mp?.duration?.coerceAtLeast(0) ?: 0
        } catch (_: Throwable) {
            0
        }
        emitEvent(
            mapOf(
                "event" to "state",
                "state" to currentState,
                "positionMs" to posMs,
                "durationMs" to durMs,
                "bufferedPercent" to bufferedPercent
            )
        )
    }

    private fun emitError(message: String) {
        emitEvent(
            mapOf(
                "event" to "error",
                "state" to "error",
                "message" to message
            )
        )
    }

    private fun emitEvent(payload: Map<String, Any?>) {
        mainHandler.post {
            try {
                eventSink?.success(payload)
            } catch (_: Throwable) {
            }
        }
    }
}
