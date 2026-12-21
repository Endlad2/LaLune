// SPDX-License-Identifier: Apache-2.0
package com.lalune.lalune

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

class ServerInstallService : Service() {
    companion object {
        private const val CHANNEL = "server_install"
        private const val ID = 4710
        var active: ServerInstallService? = null
            private set
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private val notifications get() = getSystemService(NotificationManager::class.java)

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        if (Build.VERSION.SDK_INT >= 26) {
            notifications.createNotificationChannel(
                NotificationChannel(CHANNEL, "Установка сервера", NotificationManager.IMPORTANCE_LOW)
            )
        }
        startForeground(ID, notification(0, "Подключение по SSH", false))
        wakeLock = getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "LaLune:ServerInstall").apply {
                setReferenceCounted(false)
                acquire(23 * 60 * 1000L)
            }
        active = this
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int) = START_NOT_STICKY

    fun update(percent: Int, status: String) {
        if (Build.VERSION.SDK_INT < 33 || checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS)
            == android.content.pm.PackageManager.PERMISSION_GRANTED) {
            notifications.notify(ID, notification(percent, status, false))
        }
    }

    fun finish(percent: Int, status: String) {
        stopForeground(STOP_FOREGROUND_REMOVE)
        if (Build.VERSION.SDK_INT < 33 || checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS)
            == android.content.pm.PackageManager.PERMISSION_GRANTED) {
            notifications.notify(ID, notification(percent, status, true))
        }
        stopSelf()
    }

    @Suppress("DEPRECATION")
    private fun notification(percent: Int, status: String, complete: Boolean): Notification {
        val app = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
        )
        val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, CHANNEL)
            else Notification.Builder(this)
        return builder
            .setSmallIcon(android.R.drawable.stat_sys_upload)
            .setContentTitle(if (complete) "Установка сервера LaLune" else "Установка сервера LaLune · $percent%")
            .setContentText(status)
            .setContentIntent(app)
            .setOnlyAlertOnce(true)
            .setOngoing(!complete)
            .setAutoCancel(complete)
            .apply { if (!complete) setProgress(100, percent, false) }
            .build()
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        stopSelf()
    }

    override fun onDestroy() {
        if (active === this) active = null
        wakeLock?.let { if (it.isHeld) it.release() }
        wakeLock = null
        super.onDestroy()
    }
}
