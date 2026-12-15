package com.example.operit_flutter_project

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.media.MediaMetadata
import android.media.session.MediaSession
import android.media.session.PlaybackState
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.provider.Settings
import android.text.TextUtils
import android.util.TypedValue
import android.view.Gravity
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.WindowManager
import android.widget.ImageButton
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.content.ContextCompat
import kotlin.math.abs

/**
 * Dedicated foreground media playback service for background audiobook TTS.
 *
 * Keeps the process alive during screen-off or multi-tasking, holds MediaSession
 * + Notification controls, manages AudioFocus & noisy headset disconnect, and
 * optionally renders a draggable system floating bubble when the app is in background.
 */
class TtsPlaybackService : Service() {

    companion object {
        const val EXTRA_OPEN_TTS_READER = "open_tts_reader"
        const val TTS_NOTIF_CHANNEL_ID = "sakura_tts_playback"
        const val TTS_NOTIF_ID = 3901

        private const val ACTION_SYNC = "com.operit.sakuraread.TTS_SYNC"
        private const val ACTION_APP_FOREGROUND = "com.operit.sakuraread.TTS_APP_FOREGROUND"
        private const val ACTION_OVERLAY_ENABLED = "com.operit.sakuraread.TTS_OVERLAY_ENABLED"
        private const val ACTION_TTS_TOGGLE = "com.operit.sakuraread.TTS_TOGGLE"
        private const val ACTION_TTS_NEXT = "com.operit.sakuraread.TTS_NEXT"
        private const val ACTION_TTS_PREV = "com.operit.sakuraread.TTS_PREV"
        private const val ACTION_TTS_STOP = "com.operit.sakuraread.TTS_STOP"

        private const val EXTRA_STATE = "state"
        private const val EXTRA_TITLE = "title"
        private const val EXTRA_SUBTITLE = "subtitle"
        private const val EXTRA_PROGRESS = "progress"
        private const val EXTRA_OVERLAY = "overlay"

        @Volatile
        var commandDispatcher: ((String) -> Unit)? = null

        @Volatile
        var duckCallback: ((Boolean) -> Unit)? = null

        @Volatile
        var isPlaybackActive: Boolean = false
            private set

        @Volatile
        var isPlayingState: Boolean = false
            private set

        @Volatile
        var appInForeground: Boolean = true
            private set

        @Volatile
        var floatingOverlayEnabled: Boolean = false
            private set

        fun syncState(
            context: Context,
            state: String,
            title: String,
            subtitle: String,
            progress: String,
            overlayEnabled: Boolean,
        ) {
            floatingOverlayEnabled = overlayEnabled
            if (state == "stopped") {
                isPlaybackActive = false
                isPlayingState = false
                try {
                    context.stopService(Intent(context, TtsPlaybackService::class.java))
                } catch (_: Exception) {
                }
                return
            }
            isPlaybackActive = true
            isPlayingState = (state == "playing")
            val intent = Intent(context, TtsPlaybackService::class.java).apply {
                action = ACTION_SYNC
                putExtra(EXTRA_STATE, state)
                putExtra(EXTRA_TITLE, title)
                putExtra(EXTRA_SUBTITLE, subtitle)
                putExtra(EXTRA_PROGRESS, progress)
                putExtra(EXTRA_OVERLAY, overlayEnabled)
            }
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (_: Exception) {
                try {
                    context.startService(intent)
                } catch (_: Exception) {
                }
            }
        }

        fun setAppForeground(context: Context, inForeground: Boolean) {
            appInForeground = inForeground
            if (!isPlaybackActive) return
            val intent = Intent(context, TtsPlaybackService::class.java).apply {
                action = ACTION_APP_FOREGROUND
            }
            try {
                context.startService(intent)
            } catch (_: Exception) {
            }
        }

        fun setOverlayEnabled(context: Context, enabled: Boolean) {
            floatingOverlayEnabled = enabled
            if (!isPlaybackActive) return
            val intent = Intent(context, TtsPlaybackService::class.java).apply {
                action = ACTION_OVERLAY_ENABLED
            }
            try {
                context.startService(intent)
            } catch (_: Exception) {
            }
        }
    }

    private var mediaSession: MediaSession? = null
    private var mediaReceiver: BroadcastReceiver? = null
    private var mediaReceiverRegistered = false
    private var noisyReceiver: BroadcastReceiver? = null
    private var noisyRegistered = false

    private var wakeLock: PowerManager.WakeLock? = null
    private var audioFocusRequest: AudioFocusRequest? = null
    private var hasAudioFocus = false
    private var pausedByTransientFocus = false

    private var currentTitle: String = "樱读听书"
    private var currentSubtitle: String = ""
    private var currentProgress: String = ""
    private var currentPlaying: Boolean = false
    private var foregroundStarted = false

    // System overlay bubble state
    private var windowManager: WindowManager? = null
    private var overlayView: View? = null
    private var overlayParams: WindowManager.LayoutParams? = null
    private var overlayExpanded = false
    private var bubbleX: Int = 24
    private var bubbleY: Int = 420
    private var bubblePlayBtn: ImageButton? = null
    private var bubbleTitleView: TextView? = null
    private var bubbleSubView: TextView? = null
    private var collapsedContainer: View? = null
    private var expandedContainer: View? = null

    private val audioFocusListener = AudioManager.OnAudioFocusChangeListener { focusChange ->
        when (focusChange) {
            AudioManager.AUDIOFOCUS_LOSS -> {
                pausedByTransientFocus = false
                hasAudioFocus = false
                dispatchCommand("pause")
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT -> {
                if (currentPlaying) {
                    pausedByTransientFocus = true
                    dispatchCommand("pause")
                }
            }
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK -> {
                duckCallback?.invoke(true)
            }
            AudioManager.AUDIOFOCUS_GAIN -> {
                duckCallback?.invoke(false)
                if (pausedByTransientFocus) {
                    pausedByTransientFocus = false
                    dispatchCommand("play")
                }
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        ensureMediaSession()
        ensureMediaReceiver()
        windowManager = getSystemService(WINDOW_SERVICE) as? WindowManager
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_SYNC -> {
                val state = intent.getStringExtra(EXTRA_STATE) ?: "paused"
                currentTitle = intent.getStringExtra(EXTRA_TITLE)?.ifBlank { null } ?: "樱读听书"
                currentSubtitle = intent.getStringExtra(EXTRA_SUBTITLE) ?: ""
                currentProgress = intent.getStringExtra(EXTRA_PROGRESS) ?: ""
                if (intent.hasExtra(EXTRA_OVERLAY)) {
                    floatingOverlayEnabled = intent.getBooleanExtra(EXTRA_OVERLAY, false)
                }
                currentPlaying = (state == "playing")
                isPlaybackActive = true
                isPlayingState = currentPlaying

                if (currentPlaying) {
                    requestAudioFocus()
                    registerNoisyReceiver()
                    acquireWakeLock()
                } else {
                    unregisterNoisyReceiver()
                    releaseWakeLock()
                }
                updateSessionAndForeground()
                syncFloatingOverlay()
            }
            ACTION_APP_FOREGROUND, ACTION_OVERLAY_ENABLED -> {
                syncFloatingOverlay()
            }
            ACTION_TTS_STOP -> {
                dispatchCommand("stop")
                stopSelf()
            }
            else -> {
                updateSessionAndForeground()
                syncFloatingOverlay()
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        removeFloatingOverlay()
        unregisterNoisyReceiver()
        abandonAudioFocus()
        releaseWakeLock()
        releaseMediaReceiver()
        releaseMediaSession()
        isPlaybackActive = false
        isPlayingState = false
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.N) {
            try {
                stopForeground(STOP_FOREGROUND_REMOVE)
            } catch (_: Exception) {
            }
        } else {
            @Suppress("DEPRECATION")
            try {
                stopForeground(true)
            } catch (_: Exception) {
            }
        }
        super.onDestroy()
    }

    private fun dispatchCommand(cmd: String) {
        commandDispatcher?.invoke(cmd)
    }

    private fun ensureMediaSession() {
        if (mediaSession != null) return
        mediaSession = MediaSession(this, "SakuraReadTts").apply {
            setCallback(object : MediaSession.Callback() {
                override fun onPlay() = dispatchCommand("play")
                override fun onPause() = dispatchCommand("pause")
                override fun onSkipToNext() = dispatchCommand("next")
                override fun onSkipToPrevious() = dispatchCommand("prev")
                override fun onStop() = dispatchCommand("stop")
                override fun onMediaButtonEvent(mediaButtonIntent: Intent): Boolean {
                    val event = if (Build.VERSION.SDK_INT >= 33) {
                        mediaButtonIntent.getParcelableExtra(
                            Intent.EXTRA_KEY_EVENT,
                            KeyEvent::class.java,
                        )
                    } else {
                        @Suppress("DEPRECATION")
                        mediaButtonIntent.getParcelableExtra(Intent.EXTRA_KEY_EVENT)
                    } ?: return super.onMediaButtonEvent(mediaButtonIntent)
                    if (event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
                        when (event.keyCode) {
                            KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE,
                            KeyEvent.KEYCODE_HEADSETHOOK -> {
                                dispatchCommand("toggle")
                                return true
                            }
                            KeyEvent.KEYCODE_MEDIA_PLAY -> {
                                dispatchCommand("play")
                                return true
                            }
                            KeyEvent.KEYCODE_MEDIA_PAUSE -> {
                                dispatchCommand("pause")
                                return true
                            }
                            KeyEvent.KEYCODE_MEDIA_NEXT -> {
                                dispatchCommand("next")
                                return true
                            }
                            KeyEvent.KEYCODE_MEDIA_PREVIOUS -> {
                                dispatchCommand("prev")
                                return true
                            }
                            KeyEvent.KEYCODE_MEDIA_STOP -> {
                                dispatchCommand("stop")
                                return true
                            }
                        }
                    }
                    return super.onMediaButtonEvent(mediaButtonIntent)
                }
            })
            isActive = true
        }
    }

    private fun releaseMediaSession() {
        try {
            mediaSession?.isActive = false
            mediaSession?.release()
        } catch (_: Exception) {
        }
        mediaSession = null
    }

    private fun ensureMediaReceiver() {
        if (mediaReceiverRegistered) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                when (intent?.action) {
                    ACTION_TTS_TOGGLE -> dispatchCommand("toggle")
                    ACTION_TTS_NEXT -> dispatchCommand("next")
                    ACTION_TTS_PREV -> dispatchCommand("prev")
                    ACTION_TTS_STOP -> dispatchCommand("stop")
                }
            }
        }
        val filter = IntentFilter().apply {
            addAction(ACTION_TTS_TOGGLE)
            addAction(ACTION_TTS_NEXT)
            addAction(ACTION_TTS_PREV)
            addAction(ACTION_TTS_STOP)
        }
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(receiver, filter, RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(receiver, filter)
        }
        mediaReceiver = receiver
        mediaReceiverRegistered = true
    }

    private fun releaseMediaReceiver() {
        if (!mediaReceiverRegistered) return
        try {
            mediaReceiver?.let { unregisterReceiver(it) }
        } catch (_: Exception) {
        }
        mediaReceiver = null
        mediaReceiverRegistered = false
    }

    private fun registerNoisyReceiver() {
        if (noisyRegistered) return
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(context: Context?, intent: Intent?) {
                if (intent?.action == AudioManager.ACTION_AUDIO_BECOMING_NOISY && currentPlaying) {
                    pausedByTransientFocus = false
                    dispatchCommand("pause")
                }
            }
        }
        val filter = IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY)
        if (Build.VERSION.SDK_INT >= 33) {
            registerReceiver(receiver, filter, RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(receiver, filter)
        }
        noisyReceiver = receiver
        noisyRegistered = true
    }

    private fun unregisterNoisyReceiver() {
        if (!noisyRegistered) return
        try {
            noisyReceiver?.let { unregisterReceiver(it) }
        } catch (_: Exception) {
        }
        noisyReceiver = null
        noisyRegistered = false
    }

    private fun requestAudioFocus() {
        if (hasAudioFocus) return
        val mgr = getSystemService(AUDIO_SERVICE) as? AudioManager ?: return
        val attrs = AudioAttributes.Builder()
            .setUsage(AudioAttributes.USAGE_MEDIA)
            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
            .build()
        val req = AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
            .setAudioAttributes(attrs)
            .setOnAudioFocusChangeListener(audioFocusListener)
            .build()
        audioFocusRequest = req
        val res = mgr.requestAudioFocus(req)
        hasAudioFocus = (res == AudioManager.AUDIOFOCUS_REQUEST_GRANTED)
    }

    private fun abandonAudioFocus() {
        val mgr = getSystemService(AUDIO_SERVICE) as? AudioManager ?: return
        val req = audioFocusRequest ?: return
        try {
            mgr.abandonAudioFocusRequest(req)
        } catch (_: Exception) {
        }
        audioFocusRequest = null
        hasAudioFocus = false
        pausedByTransientFocus = false
    }

    private fun acquireWakeLock() {
        val pm = getSystemService(POWER_SERVICE) as? PowerManager ?: return
        if (wakeLock == null) {
            wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "SakuraRead:TtsWakeLock").apply {
                setReferenceCounted(false)
            }
        }
        try {
            if (wakeLock?.isHeld != true) {
                wakeLock?.acquire(4 * 60 * 60 * 1000L)
            }
        } catch (_: Exception) {
        }
    }

    private fun releaseWakeLock() {
        try {
            if (wakeLock?.isHeld == true) {
                wakeLock?.release()
            }
        } catch (_: Exception) {
        }
    }

    private fun updateSessionAndForeground() {
        ensureMediaSession()
        val session = mediaSession ?: return
        val actions = PlaybackState.ACTION_PLAY or
            PlaybackState.ACTION_PAUSE or
            PlaybackState.ACTION_PLAY_PAUSE or
            PlaybackState.ACTION_SKIP_TO_NEXT or
            PlaybackState.ACTION_SKIP_TO_PREVIOUS or
            PlaybackState.ACTION_STOP
        val pbState = PlaybackState.Builder()
            .setActions(actions)
            .setState(
                if (currentPlaying) PlaybackState.STATE_PLAYING else PlaybackState.STATE_PAUSED,
                PlaybackState.PLAYBACK_POSITION_UNKNOWN,
                if (currentPlaying) 1.0f else 0.0f,
            )
            .build()
        session.setPlaybackState(pbState)
        val artistLine = listOf(currentSubtitle, currentProgress)
            .filter { it.isNotBlank() }
            .joinToString(" · ")
            .ifEmpty { "樱读听书" }
        session.setMetadata(
            MediaMetadata.Builder()
                .putString(MediaMetadata.METADATA_KEY_TITLE, currentTitle)
                .putString(MediaMetadata.METADATA_KEY_ARTIST, artistLine)
                .build(),
        )
        session.isActive = true

        val notif = buildNotification(session)
        if (!foregroundStarted) {
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    startForeground(
                        TTS_NOTIF_ID,
                        notif,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK,
                    )
                } else {
                    startForeground(TTS_NOTIF_ID, notif)
                }
                foregroundStarted = true
            } catch (_: Exception) {
            }
        } else {
            val mgr = getSystemService(NOTIFICATION_SERVICE) as? NotificationManager
            try {
                mgr?.notify(TTS_NOTIF_ID, notif)
            } catch (_: Exception) {
            }
        }
    }

    private fun buildNotification(session: MediaSession): Notification {
        val mgr = getSystemService(NOTIFICATION_SERVICE) as? NotificationManager
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O && mgr != null) {
            if (mgr.getNotificationChannel(TTS_NOTIF_CHANNEL_ID) == null) {
                val ch = NotificationChannel(
                    TTS_NOTIF_CHANNEL_ID,
                    "樱读听书控制",
                    NotificationManager.IMPORTANCE_LOW,
                ).apply {
                    description = "后台、锁屏、通知栏与蓝牙耳机听书播放控制"
                }
                mgr.createNotificationChannel(ch)
            }
        }

        fun pendingAction(action: String, reqCode: Int): PendingIntent {
            val intent = Intent(action).setPackage(packageName)
            val flags = PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
            return PendingIntent.getBroadcast(this, reqCode, intent, flags)
        }

        val contentIntent = PendingIntent.getActivity(
            this,
            0,
            Intent(this, MainActivity::class.java).apply {
                flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                putExtra(EXTRA_OPEN_TTS_READER, true)
            },
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )

        val contentLine = buildString {
            if (currentSubtitle.isNotBlank()) append(currentSubtitle)
            if (currentProgress.isNotBlank()) {
                if (isNotEmpty()) append(" · ")
                append(currentProgress)
            }
            if (isEmpty()) append(if (currentPlaying) "正在后台朗读" else "已暂停")
        }

        val style = Notification.MediaStyle()
            .setMediaSession(session.sessionToken)
            .setShowActionsInCompactView(0, 1, 2)

        return Notification.Builder(this, TTS_NOTIF_CHANNEL_ID)
            .setSmallIcon(R.mipmap.ic_launcher)
            .setContentTitle(currentTitle)
            .setContentText(contentLine)
            .setContentIntent(contentIntent)
            .setOngoing(currentPlaying)
            .setOnlyAlertOnce(true)
            .setStyle(style)
            .addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_media_previous,
                    "上一段",
                    pendingAction(ACTION_TTS_PREV, 101),
                ).build(),
            )
            .addAction(
                Notification.Action.Builder(
                    if (currentPlaying) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play,
                    if (currentPlaying) "暂停" else "继续",
                    pendingAction(ACTION_TTS_TOGGLE, 102),
                ).build(),
            )
            .addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_media_next,
                    "下一段",
                    pendingAction(ACTION_TTS_NEXT, 103),
                ).build(),
            )
            .addAction(
                Notification.Action.Builder(
                    android.R.drawable.ic_menu_close_clear_cancel,
                    "停止",
                    pendingAction(ACTION_TTS_STOP, 104),
                ).build(),
            )
            .build()
    }

    // ==================== System Floating Audiobook Bubble ====================

    private fun dp(v: Int): Int =
        TypedValue.applyDimension(
            TypedValue.COMPLEX_UNIT_DIP,
            v.toFloat(),
            resources.displayMetrics,
        ).toInt()

    private fun syncFloatingOverlay() {
        val shouldShow = isPlaybackActive &&
            floatingOverlayEnabled &&
            !appInForeground &&
            Settings.canDrawOverlays(this)
        if (!shouldShow) {
            removeFloatingOverlay()
            return
        }
        if (overlayView == null) {
            createFloatingOverlay()
        } else {
            refreshOverlayContent()
        }
    }

    private fun createFloatingOverlay() {
        val wm = windowManager ?: return
        val params = WindowManager.LayoutParams(
            WindowManager.LayoutParams.WRAP_CONTENT,
            WindowManager.LayoutParams.WRAP_CONTENT,
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY
            } else {
                @Suppress("DEPRECATION")
                WindowManager.LayoutParams.TYPE_PHONE
            },
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
                WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN,
            PixelFormat.TRANSLUCENT,
        ).apply {
            gravity = Gravity.TOP or Gravity.START
            x = bubbleX
            y = bubbleY
        }

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
        }

        // Collapsed 50dp sakura bubble
        val bubble = LinearLayout(this).apply {
            val size = dp(50)
            layoutParams = LinearLayout.LayoutParams(size, size)
            gravity = Gravity.CENTER
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(Color.parseColor("#E61E222B"))
                setStroke(dp(2), Color.parseColor("#FFFFB7C5"))
            }
            elevation = dp(6).toFloat()
            val icon = ImageView(this@TtsPlaybackService).apply {
                setImageResource(R.mipmap.ic_launcher)
                val pad = dp(8)
                setPadding(pad, pad, pad, pad)
                scaleType = ImageView.ScaleType.CENTER_CROP
            }
            addView(icon, LinearLayout.LayoutParams(size, size))
        }

        // Expanded pill panel
        val pill = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(dp(12), dp(8), dp(6), dp(8))
            background = GradientDrawable().apply {
                shape = GradientDrawable.RECTANGLE
                cornerRadius = dp(24).toFloat()
                setColor(Color.parseColor("#EB1E222B"))
                setStroke(dp(1), Color.parseColor("#44FFB7C5"))
            }
            elevation = dp(8).toFloat()
            visibility = View.GONE
        }

        val infoCol = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
        }
        val titleTv = TextView(this).apply {
            setTextColor(Color.WHITE)
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 12.5f)
            maxLines = 1
            maxWidth = dp(136)
            ellipsize = TextUtils.TruncateAt.END
            paint.isFakeBoldText = true
        }
        val subTv = TextView(this).apply {
            setTextColor(Color.parseColor("#CCFFB7C5"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 10.5f)
            maxLines = 1
            maxWidth = dp(136)
            ellipsize = TextUtils.TruncateAt.END
        }
        infoCol.addView(titleTv)
        infoCol.addView(subTv)
        infoCol.setOnClickListener { openReaderFromOverlay() }
        pill.addView(infoCol)

        fun iconBtn(resId: Int, desc: String, onClick: () -> Unit): ImageButton {
            return ImageButton(this).apply {
                setImageResource(resId)
                contentDescription = desc
                setBackgroundColor(Color.TRANSPARENT)
                setColorFilter(Color.WHITE)
                val pad = dp(6)
                setPadding(pad, pad, pad, pad)
                val s = dp(34)
                layoutParams = LinearLayout.LayoutParams(s, s)
                setOnClickListener { onClick() }
            }
        }

        pill.addView(iconBtn(android.R.drawable.ic_media_previous, "上一段") { dispatchCommand("prev") })
        val playBtn = iconBtn(android.R.drawable.ic_media_pause, "暂停或继续") { dispatchCommand("toggle") }
        pill.addView(playBtn)
        pill.addView(iconBtn(android.R.drawable.ic_media_next, "下一段") { dispatchCommand("next") })
        pill.addView(iconBtn(android.R.drawable.ic_menu_view, "回到阅读页") { openReaderFromOverlay() })
        pill.addView(iconBtn(android.R.drawable.ic_menu_close_clear_cancel, "停止听书") {
            dispatchCommand("stop")
            removeFloatingOverlay()
        })
        val collapseBtn = TextView(this).apply {
            text = "收起"
            setTextColor(Color.parseColor("#AAFFFFFF"))
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 11f)
            setPadding(dp(6), dp(6), dp(6), dp(6))
            setOnClickListener {
                overlayExpanded = false
                syncExpandedState()
            }
        }
        pill.addView(collapseBtn)

        root.addView(bubble)
        root.addView(pill)

        attachDragListener(bubble, params, wm) {
            overlayExpanded = true
            syncExpandedState()
        }
        attachDragListener(infoCol, params, wm) {
            openReaderFromOverlay()
        }

        overlayView = root
        overlayParams = params
        collapsedContainer = bubble
        expandedContainer = pill
        bubblePlayBtn = playBtn
        bubbleTitleView = titleTv
        bubbleSubView = subTv
        overlayExpanded = false
        refreshOverlayContent()
        syncExpandedState()

        try {
            wm.addView(root, params)
        } catch (_: Exception) {
            overlayView = null
            overlayParams = null
        }
    }

    private fun attachDragListener(
        target: View,
        params: WindowManager.LayoutParams,
        wm: WindowManager,
        onTap: () -> Unit,
    ) {
        val touchSlop = ViewConfiguration.get(this).scaledTouchSlop
        var startX = 0
        var startY = 0
        var downRawX = 0f
        var downRawY = 0f
        var moved = false
        target.setOnTouchListener { _, event ->
            val metrics = resources.displayMetrics
            val maxX = (metrics.widthPixels - dp(56)).coerceAtLeast(0)
            val maxY = (metrics.heightPixels - dp(80)).coerceAtLeast(0)
            when (event.action) {
                MotionEvent.ACTION_DOWN -> {
                    startX = params.x
                    startY = params.y
                    downRawX = event.rawX
                    downRawY = event.rawY
                    moved = false
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = (event.rawX - downRawX).toInt()
                    val dy = (event.rawY - downRawY).toInt()
                    if (abs(dx) > touchSlop || abs(dy) > touchSlop) {
                        moved = true
                    }
                    if (moved) {
                        params.x = (startX + dx).coerceIn(0, maxX)
                        params.y = (startY + dy).coerceIn(dp(24), maxY)
                        bubbleX = params.x
                        bubbleY = params.y
                        try {
                            overlayView?.let { wm.updateViewLayout(it, params) }
                        } catch (_: Exception) {
                        }
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    if (!moved) {
                        onTap()
                    } else if (!overlayExpanded) {
                        val centerX = params.x + dp(25)
                        params.x = if (centerX < metrics.widthPixels / 2) dp(10) else maxX - dp(10)
                        bubbleX = params.x
                        try {
                            overlayView?.let { wm.updateViewLayout(it, params) }
                        } catch (_: Exception) {
                        }
                    }
                    true
                }
                else -> false
            }
        }
    }

    private fun syncExpandedState() {
        collapsedContainer?.visibility = if (overlayExpanded) View.GONE else View.VISIBLE
        expandedContainer?.visibility = if (overlayExpanded) View.VISIBLE else View.GONE
        val wm = windowManager
        val view = overlayView
        val params = overlayParams
        if (wm != null && view != null && params != null) {
            val metrics = resources.displayMetrics
            if (overlayExpanded && params.x > metrics.widthPixels / 3) {
                params.x = dp(12)
            }
            try {
                wm.updateViewLayout(view, params)
            } catch (_: Exception) {
            }
        }
    }

    private fun refreshOverlayContent() {
        bubbleTitleView?.text = currentTitle
        bubbleSubView?.text = currentProgress.ifBlank { currentSubtitle.ifBlank { if (currentPlaying) "正在朗读" else "已暂停" } }
        bubblePlayBtn?.setImageResource(
            if (currentPlaying) android.R.drawable.ic_media_pause else android.R.drawable.ic_media_play,
        )
    }

    private fun openReaderFromOverlay() {
        val intent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
            putExtra(EXTRA_OPEN_TTS_READER, true)
        }
        try {
            startActivity(intent)
        } catch (_: Exception) {
        }
        dispatchCommand("open_reader")
    }

    private fun removeFloatingOverlay() {
        val view = overlayView ?: return
        overlayView = null
        overlayParams = null
        collapsedContainer = null
        expandedContainer = null
        bubblePlayBtn = null
        bubbleTitleView = null
        bubbleSubView = null
        try {
            windowManager?.removeViewImmediate(view)
        } catch (_: Exception) {
        }
    }
}
