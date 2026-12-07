package ua.edu.kart.schedule

import android.content.Context
import androidx.work.Constraints
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.WorkManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * MainActivity wires the `ua.edu.kart.schedule/widget` MethodChannel to the
 * AppWidgetProvider so the Flutter side can push the selected group to the
 * home-screen widget and ask it to redraw.
 */
class MainActivity : FlutterActivity() {

    private companion object {
        const val CHANNEL = "ua.edu.kart.schedule/widget"
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "setWidgetGroup" -> {
                        val group = call.argument<String>("group")
                        val apiBase = call.argument<String>("api_base")
                        if (group.isNullOrEmpty()) {
                            result.error("no_group", "group is required", null)
                            return@setMethodCallHandler
                        }
                        val prefs = getSharedPreferences(
                            NextLessonWidgetProvider.PREFS,
                            Context.MODE_PRIVATE,
                        )
                        prefs.edit().apply {
                            putString(NextLessonWidgetProvider.KEY_GROUP, group)
                            if (!apiBase.isNullOrEmpty()) {
                                putString(
                                    NextLessonWidgetProvider.KEY_API_BASE,
                                    apiBase,
                                )
                            }
                        }.apply()
                        NextLessonWidgetProvider.refreshAll(this)
                        NextLessonWidgetProvider.scheduleRefresh(this)
                        enqueueOneTimeFetch(this)
                        result.success(null)
                    }
                    "refreshWidget" -> {
                        NextLessonWidgetProvider.refreshAll(this)
                        NextLessonWidgetProvider.scheduleRefresh(this)
                        enqueueOneTimeFetch(this)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private fun enqueueOneTimeFetch(context: Context) {
        try {
            WorkManager.getInstance(context)
                .enqueueUniqueWork(
                    "ukrduzt_widget_fetch_one",
                    ExistingWorkPolicy.REPLACE,
                    OneTimeWorkRequestBuilder<WidgetFetchWorker>()
                        .setConstraints(
                            Constraints.Builder()
                                .setRequiredNetworkType(NetworkType.CONNECTED)
                                .build(),
                        )
                        .build(),
                )
        } catch (_: Exception) {
            // WorkManager not initialised defensively; periodic worker still runs.
        }
    }
}
