package ua.edu.kart.schedule

import android.app.Application
import android.util.Log
import androidx.work.Configuration
import androidx.work.WorkManager

class UkrduztApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        try {
            WorkManager.initialize(this, Configuration.Builder().build())
        } catch (error: RuntimeException) {
            Log.e(
                "UkrduztWidget",
                "WorkManager unavailable; continuing without background widget updates",
                error,
            )
        }
    }
}
