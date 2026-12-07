package ua.edu.kart.schedule

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.widget.RemoteViews
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.time.Duration

class NextLessonWidgetProvider : AppWidgetProvider() {

    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
    ) {
        appWidgetIds.forEach { id -> renderWidget(context, appWidgetManager, id) }
        scheduleRefresh(context)
    }

    companion object {
        const val PREFS = "ukrduzt_widget_prefs"
        const val KEY_GROUP = "selected_group"
        const val KEY_API_BASE = "api_base"
        const val KEY_PAYLOAD_SUBJECT = "subject"
        const val KEY_PAYLOAD_TIME = "time"
        const val KEY_PAYLOAD_ROOM = "room"
        const val KEY_PAYLOAD_STARTS_IN = "starts_in"
        const val KEY_HAS_LESSON = "has_lesson"

        const val DEFAULT_API_BASE = "https://ukrduzt-schedule.onrender.com"

        fun refreshAll(context: Context) {
            val mgr = AppWidgetManager.getInstance(context)
            val ids = mgr.getAppWidgetIds(
                ComponentName(context, NextLessonWidgetProvider::class.java),
            )
            ids.forEach { id -> renderWidget(context, mgr, id) }
        }

        private fun renderWidget(
            context: Context,
            mgr: AppWidgetManager,
            widgetId: Int,
        ) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val views = RemoteViews(context.packageName, R.layout.widget_next_lesson)
            val hasLesson = prefs.getBoolean(KEY_HAS_LESSON, false)
            val group = prefs.getString(KEY_GROUP, "")

            if (hasLesson) {
                val subject = prefs.getString(KEY_PAYLOAD_SUBJECT, "") ?: ""
                val time = prefs.getString(KEY_PAYLOAD_TIME, "") ?: ""
                val room = prefs.getString(KEY_PAYLOAD_ROOM, "") ?: ""
                val startsIn = prefs.getString(KEY_PAYLOAD_STARTS_IN, "") ?: ""
                views.setTextViewText(R.id.widget_subject, subject.ifEmpty { "Пара" })
                views.setTextViewText(
                    R.id.widget_meta,
                    buildMetaLine(time, room, startsIn),
                )
            } else {
                views.setTextViewText(
                    R.id.widget_subject,
                    context.getString(R.string.widget_no_lesson),
                )
                views.setTextViewText(
                    R.id.widget_meta,
                    if (group.isNullOrEmpty()) {
                        "Оберіть групу в додатку"
                    } else {
                        "На найближчий час порожньо"
                    },
                )
            }

            val openIntent = if (!group.isNullOrEmpty()) {
                Intent(Intent.ACTION_VIEW, Uri.parse("ukrduzt://group/$group"))
            } else {
                context.packageManager.getLaunchIntentForPackage(context.packageName)
                    ?: Intent()
            }
            openIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            val pi = PendingIntent.getActivity(
                context,
                widgetId,
                openIntent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            views.setOnClickPendingIntent(R.id.widget_root, pi)
            mgr.updateAppWidget(widgetId, views)
        }

        private fun buildMetaLine(
            time: String,
            room: String,
            startsIn: String,
        ): String {
            val parts = mutableListOf<String>()
            if (time.isNotEmpty()) parts.add(time)
            if (room.isNotEmpty()) parts.add(room)
            if (startsIn.isNotEmpty()) parts.add(startsIn)
            return parts.joinToString(" • ")
        }

        fun scheduleRefresh(context: Context) {
            try {
                val req = PeriodicWorkRequestBuilder<WidgetFetchWorker>(
                    Duration.ofMinutes(15),
                ).setConstraints(
                    Constraints.Builder()
                        .setRequiredNetworkType(NetworkType.CONNECTED)
                        .build(),
                ).build()
                WorkManager.getInstance(context).enqueueUniquePeriodicWork(
                    "ukrduzt_widget_fetch",
                    ExistingPeriodicWorkPolicy.UPDATE,
                    req,
                )
            } catch (_: Exception) {
                // Ignore when WorkManager is not yet initialised.
            }
        }
    }
}

class WidgetFetchWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        val ctx = applicationContext
        val prefs = ctx.getSharedPreferences(
            NextLessonWidgetProvider.PREFS,
            Context.MODE_PRIVATE,
        )
        val group = prefs.getString(NextLessonWidgetProvider.KEY_GROUP, null)
        if (group.isNullOrEmpty()) {
            prefs.edit()
                .putBoolean(NextLessonWidgetProvider.KEY_HAS_LESSON, false)
                .remove(NextLessonWidgetProvider.KEY_PAYLOAD_SUBJECT)
                .remove(NextLessonWidgetProvider.KEY_PAYLOAD_TIME)
                .remove(NextLessonWidgetProvider.KEY_PAYLOAD_ROOM)
                .remove(NextLessonWidgetProvider.KEY_PAYLOAD_STARTS_IN)
                .apply()
            NextLessonWidgetProvider.refreshAll(ctx)
            return@withContext Result.success()
        }

        val rawBase = prefs.getString(
            NextLessonWidgetProvider.KEY_API_BASE,
            NextLessonWidgetProvider.DEFAULT_API_BASE,
        ) ?: NextLessonWidgetProvider.DEFAULT_API_BASE
        val base = rawBase.trimEnd('/')
        val encodedGroup = URLEncoder.encode(group, "UTF-8")
        val url = URL("$base/api/v1/widget/$encodedGroup")
        var conn: HttpURLConnection? = null
        try {
            conn = (url.openConnection() as HttpURLConnection).apply {
                connectTimeout = 10_000
                readTimeout = 10_000
                setRequestProperty("User-Agent", "UkrDUZT-Schedule-Widget/1.0 (Android)")
            }
            if (conn.responseCode == HttpURLConnection.HTTP_NOT_FOUND) {
                prefs.edit()
                    .putBoolean(NextLessonWidgetProvider.KEY_HAS_LESSON, false)
                    .remove(NextLessonWidgetProvider.KEY_PAYLOAD_SUBJECT)
                    .remove(NextLessonWidgetProvider.KEY_PAYLOAD_TIME)
                    .remove(NextLessonWidgetProvider.KEY_PAYLOAD_ROOM)
                    .remove(NextLessonWidgetProvider.KEY_PAYLOAD_STARTS_IN)
                    .apply()
                NextLessonWidgetProvider.refreshAll(ctx)
                return@withContext Result.success()
            }
            if (conn.responseCode !in 200..299) {
                return@withContext Result.retry()
            }

            val body = conn.inputStream.bufferedReader().use { it.readText() }
            val json = JSONObject(body)
            val hasLesson = json.optBoolean("has_lesson", false)
            val lesson = json.optJSONObject("next_lesson")

            prefs.edit().apply {
                putBoolean(NextLessonWidgetProvider.KEY_HAS_LESSON, hasLesson)
                if (hasLesson && lesson != null) {
                    putString(
                        NextLessonWidgetProvider.KEY_PAYLOAD_SUBJECT,
                        lesson.optString("subject", "Пара"),
                    )
                    val start = lesson.optString("time_start", "")
                    val end = lesson.optString("time_end", "")
                    putString(
                        NextLessonWidgetProvider.KEY_PAYLOAD_TIME,
                        if (start.isNotEmpty() && end.isNotEmpty()) "$start–$end" else start,
                    )
                    putString(
                        NextLessonWidgetProvider.KEY_PAYLOAD_ROOM,
                        lesson.optString("room", ""),
                    )
                    putString(
                        NextLessonWidgetProvider.KEY_PAYLOAD_STARTS_IN,
                        lesson.optString("starts_in", ""),
                    )
                } else {
                    remove(NextLessonWidgetProvider.KEY_PAYLOAD_SUBJECT)
                    remove(NextLessonWidgetProvider.KEY_PAYLOAD_TIME)
                    remove(NextLessonWidgetProvider.KEY_PAYLOAD_ROOM)
                    remove(NextLessonWidgetProvider.KEY_PAYLOAD_STARTS_IN)
                }
            }.apply()

            NextLessonWidgetProvider.refreshAll(ctx)
            Result.success()
        } catch (_: Exception) {
            Result.retry()
        } finally {
            conn?.disconnect()
        }
    }
}
