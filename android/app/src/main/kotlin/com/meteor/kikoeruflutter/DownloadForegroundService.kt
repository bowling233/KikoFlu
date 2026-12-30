package com.meteor.kikoeruflutter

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
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.Locale
import kotlin.math.roundToInt

private const val TAG = "KikoFluDownload"

/**
 * 下载期间的前台服务。
 *
 * 退到后台且没有前台服务的进程被系统视为 cached 进程：5 分钟内 CPU 超过约
 * 25 秒就会以 "excessive cpu" 被杀。下载进行期间持有 dataSync 前台服务可以把
 * 进程提升到 perceptible 档位，从而不在这个检查范围内；全部下载结束后立即释放。
 *
 * 生命周期完全由 Dart 侧掌控：本应用的 FlutterEngine 由 audio_service 缓存，
 * 不随 Activity 销毁，所以从最近任务划掉应用后下载仍会继续，服务也随之保留；
 * 只在引擎即将销毁（Dart 侧已不存在）时由 [DownloadForegroundServicePlugin] 代为收尾。
 */
class DownloadForegroundService : Service() {
    companion object {
        private const val CHANNEL_ID = "download_progress"
        private const val NOTIFICATION_ID = 0x4B44
        private const val WAKE_LOCK_TAG = "KikoFlu:Download"

        // 每次进度更新都会续期；进程意外消失后锁会在超时后自动释放。
        private const val WAKE_LOCK_TIMEOUT_MS = 10 * 60 * 1000L

        // 最近一次进度，服务重建时据此生成通知。
        private var progressCount = 0
        private var progressReceived = 0L
        private var progressTotal = 0L
        private var serviceRunning = false
        private var wakeLock: PowerManager.WakeLock? = null

        fun start(context: Context, count: Int, received: Long, total: Long) {
            saveProgress(count, received, total)
            ContextCompat.startForegroundService(
                context,
                Intent(context, DownloadForegroundService::class.java)
            )
        }

        fun update(context: Context, count: Int, received: Long, total: Long) {
            saveProgress(count, received, total)
            // Dart may issue the first update during engine recovery, before
            // the service's onStartCommand has run. Treat update as an
            // idempotent start request so a missed initial start cannot leave
            // downloads unprotected in the background.
            if (!serviceRunning) {
                start(context, count, received, total)
                return
            }
            renewWakeLock(context)
            context.getSystemService(NotificationManager::class.java)
                ?.notify(NOTIFICATION_ID, buildNotification(context))
        }

        fun stop(context: Context) {
            context.stopService(Intent(context, DownloadForegroundService::class.java))
        }

        private fun saveProgress(count: Int, received: Long, total: Long) {
            progressCount = count
            progressReceived = received
            progressTotal = total
        }

        // 熄屏后 CPU 可能休眠导致传输停滞。先释放再获取以重置超时。
        private fun renewWakeLock(context: Context) {
            val lock = wakeLock ?: context.getSystemService(PowerManager::class.java)
                ?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, WAKE_LOCK_TAG)
                ?.apply { setReferenceCounted(false) }
                ?: return
            wakeLock = lock
            if (lock.isHeld) lock.release()
            lock.acquire(WAKE_LOCK_TIMEOUT_MS)
        }

        private fun releaseWakeLock() {
            wakeLock?.let { if (it.isHeld) it.release() }
            wakeLock = null
        }

        private fun ensureChannel(context: Context) {
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            if (manager.getNotificationChannel(CHANNEL_ID) != null) return
            val channel = NotificationChannel(
                CHANNEL_ID,
                context.getString(R.string.download_notification_channel),
                NotificationManager.IMPORTANCE_LOW
            ).apply {
                setShowBadge(false)
            }
            manager.createNotificationChannel(channel)
        }

        private fun percent(): Int =
            if (progressTotal > 0) (100.0 * progressReceived / progressTotal).roundToInt() else 0

        private fun buildNotification(context: Context): Notification {
            ensureChannel(context)
            val builder = NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.stat_sys_download)
                .setContentTitle(
                    context.resources.getQuantityString(
                        R.plurals.download_notification_title,
                        progressCount,
                        progressCount
                    )
                )
                .setContentText(progressText(context))
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setSilent(true)
                .setCategory(NotificationCompat.CATEGORY_PROGRESS)
                .setForegroundServiceBehavior(NotificationCompat.FOREGROUND_SERVICE_IMMEDIATE)
            if (progressTotal > 0) {
                builder.setProgress(100, percent(), false)
            } else {
                builder.setProgress(0, 0, true)
            }
            context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
                builder.setContentIntent(
                    PendingIntent.getActivity(
                        context,
                        0,
                        it,
                        PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE
                    )
                )
            }
            return builder.build()
        }

        private fun progressText(context: Context): String {
            val received = formatBytes(progressReceived)
            if (progressTotal > 0) {
                return context.getString(
                    R.string.download_notification_progress,
                    received,
                    formatBytes(progressTotal),
                    percent()
                )
            }
            return context.getString(R.string.download_notification_received, received)
        }

        private fun formatBytes(bytes: Long): String {
            if (bytes < 1024) return "$bytes B"
            val units = arrayOf("KB", "MB", "GB", "TB")
            var value = bytes.toDouble() / 1024
            var unit = 0
            while (value >= 1024 && unit < units.lastIndex) {
                value /= 1024
                unit++
            }
            val digits = if (value >= 100) 0 else if (value >= 10) 1 else 2
            return String.format(Locale.getDefault(), "%.${digits}f %s", value, units[unit])
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = buildNotification(this)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        serviceRunning = true
        renewWakeLock(this)
        // 被杀后不自动重启：Flutter 引擎已不在，重启也只是一个空服务。
        return START_NOT_STICKY
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        // Android 15+ 对 dataSync 前台服务有累计时长上限。先停止保活，再通知
        // Dart 侧暂停下载，避免进程退回 cached 状态后被 "excessive cpu" 杀掉。
        Log.i(TAG, "Foreground service timed out (startId=$startId, type=$fgsType)")
        releaseWakeLock()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
        DownloadForegroundServicePlugin.notifyTimeout()
    }

    override fun onDestroy() {
        serviceRunning = false
        releaseWakeLock()
        super.onDestroy()
    }
}

/** Dart 侧 [CHANNEL] 通道的入口，由 MainActivity 注册。 */
class DownloadForegroundServicePlugin private constructor(
    private val context: Context
) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "com.meteor.kikoeruflutter/download_foreground"

        private var channel: MethodChannel? = null
        private var appContext: Context? = null

        // 引擎销毁时（例如 audio_service 停止播放服务后回收引擎）Dart 侧已无法
        // 再调用 stop，这里代为停止服务，避免留下孤儿通知和 WakeLock。
        private val engineListener = object : FlutterEngine.EngineLifecycleListener {
            override fun onPreEngineRestart() = Unit

            override fun onEngineWillDestroy() {
                appContext?.let { DownloadForegroundService.stop(it) }
            }
        }

        fun register(engine: FlutterEngine, context: Context) {
            appContext = context.applicationContext
            channel = MethodChannel(engine.dartExecutor.binaryMessenger, CHANNEL).also {
                it.setMethodCallHandler(DownloadForegroundServicePlugin(appContext!!))
            }
            // Activity 重建会再次注册，先移除避免重复监听。
            engine.removeEngineLifecycleListener(engineListener)
            engine.addEngineLifecycleListener(engineListener)
        }

        fun notifyTimeout() {
            channel?.invokeMethod("onTimeout", null)
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "start" -> {
                    DownloadForegroundService.start(
                        context,
                        call.argument<Int>("count") ?: 0,
                        call.argument<Number>("receivedBytes")?.toLong() ?: 0L,
                        call.argument<Number>("totalBytes")?.toLong() ?: 0L
                    )
                    result.success(null)
                }
                "update" -> {
                    DownloadForegroundService.update(
                        context,
                        call.argument<Int>("count") ?: 0,
                        call.argument<Number>("receivedBytes")?.toLong() ?: 0L,
                        call.argument<Number>("totalBytes")?.toLong() ?: 0L
                    )
                    result.success(null)
                }
                "stop" -> {
                    DownloadForegroundService.stop(context)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: Exception) {
            // Android 12+ 禁止从后台启动前台服务；保活失败不影响下载本身。
            Log.w(TAG, "Method ${call.method} failed", e)
            result.error("download_foreground_failed", e.message, null)
        }
    }
}
