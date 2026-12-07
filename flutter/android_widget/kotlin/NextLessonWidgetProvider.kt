package ua.edu.kart.schedule

import android.app.PendingIntent
import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.SharedPreferences
import android.net.Uri
import android.util.Log
import android.widget.RemoteViews
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.time.Duration

/**
 * Home-screen widget that shows the user's next lesson ("наступна пара").
 *
 * The widget is registered in res/xml/next_lesson_widget_info.xml and the
 * RemoteViews layout in res/layout/widget_next_lesson.xml. It fetches a tiny
 * payload from the backend's /api/v1/widget/<group> endpoint every 15 minutes
 * (WorkManager periodic worker) and after every app launch via
 * [scheduleRefresh]. The selected group is read from the SharedPreferences key
 * the Flutter app writes (flutter.shared_preferences maps to
 * FlutterSharedPreferences.xml); if no group is set the widget shows a hint to
 * open the app and pick one.
 *
 * Tapping the widget opens the app (the MainActivity launcher intent), and if
 * a group is configured it fires a ukrduzt:// deep link so the app lands on
 * that group's schedule.
 */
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

        // Fallback API base when the app hasn't pushed one into widget prefs
        // yet (first install, or the Flutter side hasn't run). Matches the
        // default baked into api_config.dart.
        const val DEFAULT_API_BASE = "https://ukrduzt-schedule.onrender.com"

        /**
         * Re-render every installed widget from outside [onUpdate] (e.g. after
         * the Flutter app writes a new group). Called by the app's MainActivity
         * via a broadcast-style static call; safe to call off the main thread.
         */
        fun refreshAll(context: Context) {
            val mgr = AppWidgetManager.getInstance(context)
            val ids = mgr.getAppWidgetIds(
                ComponentName(context, NextLessonWidgetProvider::class.java)
            )
            ids.forEach { renderWidget(context, mgr, it) }
            scheduleRefresh(context)
        }

        private fun renderWidget(
            context: Context,
            mgr: AppWidgetManager,
            widgetId: Int,
        ) {
            val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
            val views = RemoteViews(context.packageName, R.layout.widget_next_lesson)
            val hasLesson = prefs.getBoolean(KEY_HAS_LESSON, false)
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
                val group = prefs.getString(KEY_GROUP, "")
                views.setTextViewText(R.id.widget_subject, "Пар немає")
                views.setTextViewText(
                    R.id.widget_meta,
                    if (group.isNullOrEmpty()) "Оберіть групу в додатку" else "На найближчий час порожньо",
                )
            }

            // Tap → open the app. If a group is set, deep-link to it.
            val group = prefs.getString(KEY_GROUP, "")
            val openIntent = if (!group.isNullOrEmpty()) {
                Intent(Intent.ACTION_VIEW, Uri.parse("ukrduzt://group/$group"))
            } else {
                context.packageManager.getLaunchIntentForPackage(context.packageName)
                    ?: Intent()
            }
            openIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            val pi = PendingIntent.getActivity(
                context, widgetId, openIntent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            views.setOnClickPendingIntent(R.id.widget_root, pi)
            mgr.updateAppWidget(widgetId, views)
        }

        private fun buildMetaLine(time: String, room: String, startsIn: String): String {
            val parts = mutableListOf<String>()
            if (time.isNotEmpty()) parts.add(time)
            if (room.isNotEmpty()) parts.add(room)
            if (startsIn.isNotEmpty()) parts.add(startsIn)
            return parts.joinToString(" • ")
        }

        /** Enqueue the periodic WorkManager job that refetches the payload. */
        fun scheduleRefresh(context: Context) {
            try {
                val req = PeriodicWorkRequestBuilder<WidgetFetchWorker>(
                    Duration.ofMinutes(15),
                ).setConstraints(
                    Constraints.Builder()
                        .setRequiredNetworkType(androidx.work.NetworkType.CONNECTED)
                        .build(),
                ).build()
                WorkManager.getInstance(context).enqueueUniquePeriodicWork(
                    "ukrduzt_widget_fetch",
                    ExistingPeriodicWorkPolicy.UPDATE,
                    req,
                )
            } catch (error: IllegalStateException) {
                Log.w(
                    "UkrduztWidget",
                    "WorkManager unavailable; widget refresh was not scheduled",
                    error,
                )
            }
        }
    }
}

/**
 * Background worker that fetches /api/v1/widget/<group> and stores the fields
 * the widget renders. Runs every ~15 min (WorkManager's floor) plus once on
 * each app launch. Failures keep the last cached payload so the widget never
 * blanks out on a transient network blip.
 */
class WidgetFetchWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    override suspend fun doWork(): Result = withContext(Dispatchers.IO) {
        try {
            val ctx = applicationContext
            val prefs = ctx.getSharedPreferences(
                NextLessonWidgetProvider.PREFS,
                Context.MODE_PRIVATE,
            )
            val group = prefs.getString(NextLessonWidgetProvider.KEY_GROUP, null)
            if (group.isNullOrEmpty()) {
                prefs.edit()
                    .putBoolean(NextLessonWidgetProvider.KEY_HAS_LESSON, false)
                    .apply()
                return@withContext Result.success()
            }
            val base = prefs.getString(
                NextLessonWidgetProvider.KEY_API_BASE,
                NextLessonWidgetProvider.DEFAULT_API_BASE,
            ) ?: NextLessonWidgetProvider.DEFAULT_API_BASE
            val url = URL(
                "$base/api/v1/widget/${java.net.URLEncoder.encode(group, "UTF-8")}",
            )
            val conn = (url.openConnection() as HttpURLConnection).apply {
                connectTimeout = 10_000
                readTimeout = 10_000
                setRequestProperty("User-Agent", "UkrDUZT-Schedule-Widget/1.0 (Android)")
            }
            try {
                if (conn.responseCode !in 200..299) {
                    throw java.io.IOException(
                        "Widget API returned HTTP ${conn.responseCode}",
                    )
                }
                conn.inputStream.bufferedReader().use { reader ->
                    val json = JSONObject(reader.readText())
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
                        }
                    }.apply()
                }
            } finally {
                conn.disconnect()
            }
            // Tell the provider to redraw now rather than wait for the next
            // onUpdate cycle.
            NextLessonWidgetProvider.refreshAll(ctx)
            Result.success()
        } catch (e: Exception) {
            Log.w("UkrduztWidget", "Widget refresh failed; keeping cached payload", e)
            Result.retry()
        }
    }
}
