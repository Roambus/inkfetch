package app.inkfetch.downloader

import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import androidx.core.app.NotificationCompat
import org.json.JSONArray
import org.json.JSONObject
import org.json.JSONTokener
import java.io.File
import java.util.Locale

/**
 * 开机或应用更新后只检查任务日志，提醒用户回到应用决定是否恢复。
 * 不展示或持久化 URL、文件名等敏感字段，不启动下载，也不修改或删除日志。
 */
class RecoveryReceiver : BroadcastReceiver() {
    companion object {
        private const val CHANNEL_ID = "inkfetch_recovery"
        private const val NOTIFICATION_ID = 4302
        private const val REQUEST_OPEN = 4314
        private const val JOURNAL_NAME = "task_journal.json"
        private val TERMINAL_STATUSES = setOf("completed", "cancelled", "canceled")
    }

    override fun onReceive(context: Context, intent: Intent?) {
        val action = intent?.action
        if (action != Intent.ACTION_BOOT_COMPLETED &&
            action != Intent.ACTION_MY_PACKAGE_REPLACED
        ) {
            return
        }

        val appContext = context.applicationContext ?: context
        val pendingResult = goAsync()
        Thread {
            try {
                if (hasUnfinishedTasks(appContext)) {
                    showRecoveryNotification(appContext)
                }
            } catch (_: Throwable) {
                // 日志损坏、IO 失败或通知受限都不能导致广播崩溃。
            } finally {
                pendingResult.finish()
            }
        }.start()
    }

    private fun hasUnfinishedTasks(context: Context): Boolean {
        val filesDir = context.filesDir
        // path_provider 2.3.x 的 documents 实际是 dataDir/app_flutter；
        // 其余位置兼容旧实现及将 documents 映射到 files 的版本。
        val documentDirs = linkedSetOf(
            File(filesDir.parentFile, "app_flutter"),
            File(filesDir, "app_flutter"),
            filesDir
        )
        val journalFiles = documentDirs.flatMap { dir ->
            listOf(File(dir, "inkfetch/$JOURNAL_NAME"), File(dir, JOURNAL_NAME))
        }

        for (journal in journalFiles) {
            try {
                if (!journal.isFile) continue
                val root = JSONTokener(journal.readText()).nextValue()
                val tasks = when (root) {
                    is JSONObject -> root.optJSONArray("tasks")
                    is JSONArray -> root
                    else -> null
                } ?: return false
                return containsUnfinishedTask(tasks)
            } catch (_: Throwable) {
                // 首个现有日志不可读或损坏时不提醒，也不读取其他旧副本。
                return false
            }
        }
        return false
    }

    private fun containsUnfinishedTask(tasks: JSONArray): Boolean {
        for (index in 0 until tasks.length()) {
            val task = tasks.optJSONObject(index) ?: continue
            val taskId = (task.opt("taskId") as? String)
                ?: (task.opt("id") as? String)
            if (taskId.isNullOrEmpty()) continue
            val status = task.optString("status", "queued")
                .lowercase(Locale.ROOT)
            // completed/cancelled 之外均视为非终态，包括 copyPending、
            // networkWaiting 以及 Dart 侧会按失败恢复的未知状态。
            if (status !in TERMINAL_STATUSES) return true
        }
        return false
    }

    private fun showRecoveryNotification(context: Context) {
        ensureChannel(context)
        val openIntent = Intent(context, MainActivity::class.java).apply {
            action = "${DownloadForegroundService.NOTIFICATION_ACTION}.open"
            putExtra(DownloadForegroundService.EXTRA_NOTIFICATION_ACTION, "open")
            addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
        }
        val pendingIntent = PendingIntent.getActivity(
            context,
            REQUEST_OPEN,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
        )
        val notification = NotificationCompat.Builder(context, CHANNEL_ID)
            .setContentTitle("墨取")
            .setContentText("有未完成的下载，打开墨取恢复")
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setAutoCancel(true)
            .setOngoing(false)
            .setOnlyAlertOnce(true)
            .setShowWhen(false)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_REMINDER)
            .setContentIntent(pendingIntent)
            .build()

        // Android 13+ 拒绝通知权限时会在这里抛出 SecurityException，
        // 由 onReceive 的统一异常处理静默降级。
        context.getSystemService(NotificationManager::class.java)
            ?.notify(NOTIFICATION_ID, notification)
    }

    private fun ensureChannel(context: Context) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = context.getSystemService(NotificationManager::class.java)
            ?: return
        if (manager.getNotificationChannel(CHANNEL_ID) != null) return
        val channel = NotificationChannel(
            CHANNEL_ID,
            "恢复提醒",
            NotificationManager.IMPORTANCE_LOW
        ).apply {
            description = "重启后提醒返回墨取处理未完成的下载"
            setShowBadge(false)
        }
        manager.createNotificationChannel(channel)
    }
}
