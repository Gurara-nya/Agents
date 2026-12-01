package io.github.gurara_nya.agents

import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * 应用离开前台时启动的前台服务：只是让系统不要冻结本应用的进程，Flutter 里与主机的 WebSocket 才能继续收消息、
 * 发审批 / 提问提醒。常驻通知里显示当前进度（几位成员在工作、几项需要你处理）。回到前台时停止。
 *
 * 不做任何别的事，进程被系统杀掉也不自动重启（START_NOT_STICKY）。
 */
class ConnectionService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val notification = AgentNotifications.connection(this, intent?.getStringExtra(EXTRA_TEXT) ?: DEFAULT_TEXT)
        try {
            // 用 startForegroundService 启动后必须先 startForeground，否则系统会让应用崩溃——即使已经不需要了。
            if (Build.VERSION.SDK_INT >= 34) {
                startForeground(AgentNotifications.CONNECTION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            } else {
                startForeground(AgentNotifications.CONNECTION_ID, notification)
            }
            running = true
        } catch (e: Exception) {
            // 例如安卓 12+ 不允许在后台启动前台服务：放弃，不影响应用本身。
            running = false
            stopSelf()
            return START_NOT_STICKY
        }
        // 启动请求发出后应用又回到了前台（例如权限对话框一闪而过）：进入前台状态后立即结束。
        if (!wanted) {
            running = false
            stopSelf()
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        running = false
        super.onDestroy()
    }

    companion object {
        private const val EXTRA_TEXT = "text"
        const val DEFAULT_TEXT = "成员需要你审批或回答时，会在这里提醒你"

        @Volatile
        var running = false
            private set

        /** 应用当前是否希望服务在跑（回到前台时清掉；还没启动完的服务据此自行结束）。 */
        @Volatile
        private var wanted = false

        /** 发出过启动请求、还没被停止（含服务尚未执行 onStartCommand 的那段时间）。 */
        val requested: Boolean get() = wanted || running

        /** 返回是否成功发起启动（应用必须还在前台或刚刚离开前台）。 */
        fun start(context: Context, text: String): Boolean = try {
            wanted = true
            val intent = Intent(context, ConnectionService::class.java).putExtra(EXTRA_TEXT, text.ifBlank { DEFAULT_TEXT })
            if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent) else context.startService(intent)
            true
        } catch (e: Exception) {
            wanted = false
            false
        }

        /** 服务已经在运行时只更新常驻通知的文字（后台里不能再调用 startForegroundService）。 */
        fun update(context: Context, text: String) {
            if (!running) return
            context.getSystemService(NotificationManager::class.java)
                ?.notify(AgentNotifications.CONNECTION_ID, AgentNotifications.connection(context, text.ifBlank { DEFAULT_TEXT }))
        }

        fun stop(context: Context) {
            wanted = false
            // 还没进入前台的服务不能直接 stopService（会触发“未及时 startForeground”的崩溃），等它自己在 onStartCommand 里结束。
            if (running) {
                context.stopService(Intent(context, ConnectionService::class.java))
                running = false
            }
        }
    }
}
