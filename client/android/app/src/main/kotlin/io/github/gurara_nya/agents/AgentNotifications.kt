package io.github.gurara_nya.agents

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.graphics.drawable.Icon
import android.os.Build
import io.flutter.plugin.common.MethodChannel

/** 正在运行的 Flutter 引擎的通道（通知按钮的广播接收器用它把操作交给 Dart）。引擎销毁时清空。 */
object Bridge {
    @Volatile
    var channel: MethodChannel? = null
}

/**
 * 系统通知：
 * - 「需要你处理」：成员请求审批、向你提问（高优先级，横幅提醒；审批通知上有「允许一次 / 拒绝」按钮）；
 * - 「成员进度」：成员都忙完了等；
 * - 「后台连接」：应用在后台时保持与主机连接的常驻通知（低优先级，无声）。
 */
object AgentNotifications {
    const val CHANNEL_ATTENTION = "attention"
    const val CHANNEL_UPDATES = "updates"
    const val CHANNEL_CONNECTION = "connection"
    const val CONNECTION_ID = 1001

    const val EXTRA_TAG = "agents.tag"
    const val EXTRA_ROOM = "agents.roomId"
    const val EXTRA_KIND = "agents.kind"
    const val EXTRA_TARGET = "agents.targetId"
    const val EXTRA_OPTION = "agents.optionId"
    const val ACTION_RESPOND = "io.github.gurara_nya.agents.RESPOND"

    private const val ACCENT = 0xFF6E8BFF.toInt()

    fun ensureChannels(context: Context) {
        if (Build.VERSION.SDK_INT < 26) return
        val nm = context.getSystemService(NotificationManager::class.java) ?: return
        nm.createNotificationChannels(
            listOf(
                NotificationChannel(CHANNEL_ATTENTION, "需要你处理", NotificationManager.IMPORTANCE_HIGH).apply {
                    description = "成员请求审批、向你提问时提醒"
                },
                NotificationChannel(CHANNEL_UPDATES, "成员进度", NotificationManager.IMPORTANCE_DEFAULT).apply {
                    description = "成员都忙完了等进度提醒"
                },
                NotificationChannel(CHANNEL_CONNECTION, "后台连接", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "应用在后台时保持与主机的连接，才能及时收到提醒"
                    setShowBadge(false)
                },
            )
        )
    }

    fun allowed(context: Context): Boolean {
        if (Build.VERSION.SDK_INT >= 33 &&
            context.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            return false
        }
        return context.getSystemService(NotificationManager::class.java)?.areNotificationsEnabled() ?: false
    }

    /** 通知标识 → 通知 ID（避开常驻通知的 ID）。 */
    fun idFor(tag: String) = (tag.hashCode() and 0x3fffffff) or 0x10000

    private fun builder(context: Context, channel: String): Notification.Builder =
        if (Build.VERSION.SDK_INT >= 26) {
            Notification.Builder(context, channel)
        } else {
            @Suppress("DEPRECATION")
            Notification.Builder(context).setPriority(
                if (channel == CHANNEL_ATTENTION) Notification.PRIORITY_HIGH else Notification.PRIORITY_DEFAULT
            )
        }

    private fun Intent.withPayload(tag: String, roomId: String?, kind: String?, targetId: String?): Intent = apply {
        putExtra(EXTRA_TAG, tag)
        putExtra(EXTRA_ROOM, roomId)
        putExtra(EXTRA_KIND, kind)
        putExtra(EXTRA_TARGET, targetId)
    }

    /** 点通知本身：打开应用（已经开着就回到前台），Dart 侧切到对应圆桌。 */
    fun openIntent(context: Context, tag: String, roomId: String?, kind: String?, targetId: String?): PendingIntent {
        val intent = Intent(context, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
            .withPayload(tag, roomId, kind, targetId)
        return PendingIntent.getActivity(
            context,
            idFor(tag),
            intent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
    }

    fun post(context: Context, args: Map<*, *>) {
        val tag = args["tag"] as? String ?: return
        val channel = args["channel"] as? String ?: CHANNEL_ATTENTION
        val title = args["title"] as? String ?: "Agents"
        val body = args["body"] as? String ?: ""
        val roomId = args["roomId"] as? String
        val kind = args["kind"] as? String
        val targetId = args["targetId"] as? String
        ensureChannels(context)
        val b = builder(context, channel)
            .setSmallIcon(R.drawable.ic_stat_agents)
            .setColor(ACCENT)
            .setContentTitle(title)
            .setContentText(body)
            .setStyle(Notification.BigTextStyle().bigText(body))
            .setAutoCancel(true)
            .setShowWhen(true)
            .setContentIntent(openIntent(context, tag, roomId, kind, targetId))
            .setCategory(
                if (kind == "approval" || kind == "question") Notification.CATEGORY_REMINDER else Notification.CATEGORY_STATUS
            )
        (args["subtext"] as? String)?.takeIf { it.isNotBlank() }?.let { b.setSubText(it) }
        val actions = (args["actions"] as? List<*>).orEmpty()
        for ((i, raw) in actions.take(3).withIndex()) {
            val a = raw as? Map<*, *> ?: continue
            val optionId = a["id"] as? String ?: continue
            val label = a["label"] as? String ?: continue
            val intent = Intent(context, NotificationActionReceiver::class.java)
                .setAction(ACTION_RESPOND)
                .withPayload(tag, roomId, kind, targetId)
                .putExtra(EXTRA_OPTION, optionId)
            val pending = PendingIntent.getBroadcast(
                context,
                idFor(tag) + i + 1,
                intent,
                PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
            )
            b.addAction(
                Notification.Action.Builder(Icon.createWithResource(context, R.drawable.ic_stat_agents), label, pending)
                    .build()
            )
        }
        context.getSystemService(NotificationManager::class.java)?.notify(idFor(tag), b.build())
    }

    fun cancel(context: Context, tag: String) {
        context.getSystemService(NotificationManager::class.java)?.cancel(idFor(tag))
    }

    fun cancelAll(context: Context) {
        val nm = context.getSystemService(NotificationManager::class.java) ?: return
        // 常驻的后台连接通知由服务自己管理，这里不动它。
        if (Build.VERSION.SDK_INT >= 23) {
            for (n in nm.activeNotifications) if (n.id != CONNECTION_ID) nm.cancel(n.tag, n.id)
        } else {
            nm.cancelAll()
        }
    }

    fun connection(context: Context, text: String): Notification {
        ensureChannels(context)
        return builder(context, CHANNEL_CONNECTION)
            .setSmallIcon(R.drawable.ic_stat_agents)
            .setColor(ACCENT)
            .setContentTitle("Agents 正在后台保持与主机的连接")
            .setContentText(text)
            .setStyle(Notification.BigTextStyle().bigText(text))
            .setOnlyAlertOnce(true)
            .setOngoing(true)
            .setShowWhen(false)
            .setContentIntent(openIntent(context, "connection", null, "open", null))
            .build()
    }
}
