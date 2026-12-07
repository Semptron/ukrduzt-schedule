package ua.edu.kart.schedule

import android.content.Context
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import androidx.work.WorkManager

/**
 * MainActivity wires the `ua.edu.kart.schedule/widget` MethodChannel to the
 * AppWidgetProvider so the Flutter side can push the selected group to the
 * home-screen widget and ask it to redraw.
 *
 * The channel handler writes the group + API base into the provider's own
 * SharedPreferences (separate from Flutter's) and calls
 * NextLessonWidgetProvider.refreshAll, which redraws every installed widget
 * and schedules the periodic WorkManager fetch.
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
                        // Single editor pass: write the group and (if provided)
                        // the API base in one apply() rather than two.
                        prefs.edit().apply {
                            putString(NextLessonWidgetProvider.KEY_GROUP, group)
                            if (!apiBase.isNullOrEmpty()) {
                                putString(
                                    NextLessonWidgetProvider.KEY_API_BASE,
                                    apiBase,
                                )
                            }
                        }.apply()
                        // Redraw right away + kick the periodic worker so the
                        // first fetch happens now rather than in ≤15 min.
                        NextLessonWidgetProvider.refreshAll(this)
                        try {
                            WorkManager.getInstance(this)
                                .enqueueUniqueWork(
                                    "ukrduzt_widget_fetch_one",
                                    androidx.work.ExistingWorkPolicy.REPLACE,
                                    androidx.work.OneTimeWorkRequestBuilder<WidgetFetchWorker>()
                                        .setConstraints(
                                            androidx.work.Constraints.Builder()
                                                .setRequiredNetworkType(
                                                    androidx.work.NetworkType.CONNECTED,
                                                )
                                                .build(),
                                        )
                                        .build(),
                                )
                        } catch (error: IllegalStateException) {
                            Log.w(
                                "UkrduztWidget",
                                "WorkManager unavailable; one-time refresh was not scheduled",
                                error,
                            )
                        }
                        result.success(null)
                    }
                    "refreshWidget" -> {
                        NextLessonWidgetProvider.refreshAll(this)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }
}
