package io.github.gurara_nya.agents

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * 审批通知上的「允许一次 / 拒绝」：交给正在运行的 Flutter 引擎去提交（它持有与主机的连接和设备令牌），
 * 成功后由 Dart 收回通知。
 *
 * 应用进程已经不在了（被系统回收）：不在后台替你批准，改成一条“点开处理”的通知——安卓 12+ 不允许从这里直接打开界面。
 */
class NotificationActionReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action != AgentNotifications.ACTION_RESPOND) return
        val tag = intent.getStringExtra(AgentNotifications.EXTRA_TAG) ?: return
        val payload = mapOf(
            "tag" to tag,
            "roomId" to intent.getStringExtra(AgentNotifications.EXTRA_ROOM),
            "kind" to intent.getStringExtra(AgentNotifications.EXTRA_KIND),
            "targetId" to intent.getStringExtra(AgentNotifications.EXTRA_TARGET),
            "optionId" to intent.getStringExtra(AgentNotifications.EXTRA_OPTION),
        )
        val channel = Bridge.channel
        if (channel != null) {
            channel.invokeMethod("notificationAction", payload)
            return
        }
        AgentNotifications.post(
            context,
            mapOf(
                "tag" to tag,
                "title" to "Agents 已被系统关闭",
                "body" to "点这里打开应用处理这项审批",
                "roomId" to payload["roomId"],
                "kind" to payload["kind"],
                "targetId" to payload["targetId"],
            ),
        )
    }
}
