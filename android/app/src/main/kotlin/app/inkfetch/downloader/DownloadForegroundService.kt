package app.inkfetch.downloader

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat

/**
 * 下载、校验与 SAF 复制期间的前台服务。真正的任务状态仍由 Flutter 控制器
 * 持有；这里只渲染通知，并把动作交给单顶 MainActivity 回传 Dart。
 */
class DownloadForegroundService : Service() {
    companion object {
        private const val CHANNEL_ID = "inkfetch_download"
        private const val NOTIFICATION_ID = 4301
        private const val EXTRA_FILE_NAME = "fileName"
        private const val EXTRA_PHASE = "phase"
        private const val EXTRA_TEXT = "text"
        private const val EXTRA_DONE = "done"
        private const val EXTRA_TOTAL = "total"
        private const val EXTRA_INDETERMINATE = "indeterminate"
        const val EXTRA_NOTIFICATION_ACTION = "notificationAction"
        private const val ACTION_START = "app.inkfetch.notification.START"
        private const val ACTION_UPDATE = "app.inkfetch.notification.UPDATE"

        const val NOTIFICATION_ACTION = "app.inkfetch.notification.ACTION"
        const val ACTION_OPEN = "open"
        const val ACTION_PAUSE = "pause"
        const val ACTION_RESUME = "resume"
        const val ACTION_CANCEL = "cancel"

        fun start(context: Context, state: Map<*, *>) {
            val intent = stateIntent(context, ACTION_START, state)
            ContextCompat.startForegroundService(context, intent)
        }

        fun update(context: Context, state: Map<*, *>) {
            val intent = stateIntent(context, ACTION_UPDATE, state)
            try {
                context.startService(intent)
            } catch (_: Throwable) {
                // 服务可能已被系统回收；重建时仍需在时限内 startForeground。
                try {
                    ContextCompat.startForegroundService(context, intent)
                } catch (_: Throwable) {
                }
            }
        }

        fun stop(context: Context) {
            try {
                context.stopService(
                    Intent(context, DownloadForegroundService::class.java)
                )
            } catch (_: Throwable) {
            }
        }

        private fun stateIntent(
            context: Context,
            action: String,
            state: Map<*, *>
        ): Intent {
            return Intent(context, DownloadForegroundService::class.java)
                .setAction(action)
                .putExtra(EXTRA_FILE_NAME, state["fileName"] as? String ?: "墨取下载")
                .putExtra(EXTRA_PHASE, state["phase"] as? String ?: "preparing")
                .putExtra(EXTRA_TEXT, state["text"] as? String ?: "正在准备…")
                .putExtra(EXTRA_DONE, (state["done"] as? Number)?.toLong() ?: 0L)
                .putExtra(EXTRA_TOTAL, (state["total"] as? Number)?.toLong() ?: 0L)
                .putExtra(
                    EXTRA_INDETERMINATE,
                    state["indeterminate"] as? Boolean ?: true
                )
        }
    }

    private var foregroundStarted = false

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureChannel()
        val notification = buildNotification(intent)
        try {
            if (!foregroundStarted || intent?.action == ACTION_START) {
                startForegroundCompat(notification)
                foregroundStarted = true
            } else {
                getSystemService(NotificationManager::class.java)
                    ?.notify(NOTIFICATION_ID, notification)
            }
        } catch (_: Throwable) {
            // 通知/前台服务受限不能反过来中断 Dart 侧下载；停止自身以释放系统限制。
            foregroundStarted = false
            stopSelf()
        }
        return START_NOT_STICKY
    }

    private fun startForegroundCompat(notification: Notification) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    private fun buildNotification(intent: Intent?): Notification {
        val fileName = intent?.getStringExtra(EXTRA_FILE_NAME) ?: "墨取下载"
        val phase = intent?.getStringExtra(EXTRA_PHASE) ?: "preparing"
        val text = intent?.getStringExtra(EXTRA_TEXT) ?: "正在准备…"
        val done = intent?.getLongExtra(EXTRA_DONE, 0L) ?: 0L
        val total = intent?.getLongExtra(EXTRA_TOTAL, 0L) ?: 0L
        val indeterminate = intent?.getBooleanExtra(EXTRA_INDETERMINATE, true) ?: true

        val builder = NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle(fileName)
            .setContentText(text)
            .setStyle(NotificationCompat.BigTextStyle().bigText(text))
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_PROGRESS)
            .setContentIntent(activityIntent(ACTION_OPEN, 4310))

        if (indeterminate || total <= 0) {
            builder.setProgress(0, 0, true)
        } else {
            val max = 1000
            val progress = ((done.coerceIn(0L, total) * max) / total)
                .toInt()
                .coerceIn(0, max)
            builder.setProgress(max, progress, false)
        }

        when (phase) {
            "downloading" -> builder.addAction(
                android.R.drawable.ic_media_pause,
                "暂停",
                activityIntent(ACTION_PAUSE, 4311)
            )
            "paused" -> builder.addAction(
                android.R.drawable.ic_media_play,
                "继续",
                activityIntent(ACTION_RESUME, 4312)
            )
        }
        if (phase == "preparing" || phase == "downloading" ||
            phase == "paused" || phase == "verifying" || phase == "copying"
        ) {
            builder.addAction(
                android.R.drawable.ic_menu_close_clear_cancel,
                when (phase) {
                    "copying" -> "取消保存"
                    "verifying" -> "跳过校验"
                    else -> "取消"
                },
                activityIntent(ACTION_CANCEL, 4313)
            )
        }
        return builder.build()
    }

    private fun activityIntent(action: String, requestCode: Int): PendingIntent {
        val intent = Intent(this, MainActivity::class.java).apply {
            this.action = "$NOTIFICATION_ACTION.$action"
            putExtra(EXTRA_NOTIFICATION_ACTION, action)
            addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        return PendingIntent.getActivity(
            this,
            requestCode,
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
    }

    override fun onDestroy() {
        try {
            stopForeground(STOP_FOREGROUND_REMOVE)
        } catch (_: Throwable) {
        }
        foregroundStarted = false
        super.onDestroy()
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(Context.NOTIFICATION_SERVICE)
            as NotificationManager
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "下载通知",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "显示下载、校验和保存进度，并保持后台任务运行"
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }
}
