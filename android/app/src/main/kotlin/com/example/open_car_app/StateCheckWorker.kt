package com.example.open_car_app

import android.content.Context
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.work.Constraints
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.NetworkType
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.WorkerParameters
import com.dexterous.flutterlocalnotifications.FlutterLocalNotificationsPlugin
import com.it_nomads.fluttersecurestorage.FlutterSecureStoragePlugin
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.sharedpreferences.SharedPreferencesPlugin
import java.util.concurrent.TimeUnit
import kotlin.coroutines.resume
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext

/**
 * The background check of the last-known state (lib/background/state_check.dart):
 * runs its Dart entry point in a Flutter engine of its own, with only the
 * plugins it uses (preferences, secure storage, notifications).
 *
 * Not the workmanager plugin: its engine gets every plugin, and when it is
 * destroyed, flutter_reactive_ble's detach drops every BLE connection of the
 * process, the app's included.
 */
class StateCheckWorker(context: Context, params: WorkerParameters) :
    CoroutineWorker(context, params) {

    override suspend fun doWork(): Result = withContext(Dispatchers.Main) {
        suspendCancellableCoroutine { continuation ->
            val main = Handler(Looper.getMainLooper())
            val loader = FlutterInjector.instance().flutterLoader()
            loader.startInitialization(applicationContext)
            var engine: FlutterEngine? = null
            var finished = false
            fun finish() {
                if (finished) return
                finished = true
                engine?.destroy()
                engine = null
                if (continuation.isActive) continuation.resume(Result.success())
            }
            continuation.invokeOnCancellation { main.post { finish() } }
            loader.ensureInitializationCompleteAsync(applicationContext, null, main) {
                if (finished) return@ensureInitializationCompleteAsync
                val flutter = FlutterEngine(applicationContext, null, false)
                engine = flutter
                flutter.plugins.add(SharedPreferencesPlugin())
                flutter.plugins.add(FlutterSecureStoragePlugin())
                flutter.plugins.add(FlutterLocalNotificationsPlugin())
                MethodChannel(flutter.dartExecutor.binaryMessenger, CHANNEL)
                    .setMethodCallHandler { call, result ->
                        if (call.method == "done") {
                            result.success(null)
                            finish()
                        } else {
                            result.notImplemented()
                        }
                    }
                flutter.dartExecutor.executeDartEntrypoint(
                    DartExecutor.DartEntrypoint(
                        loader.findAppBundlePath(),
                        ENTRYPOINT_LIBRARY,
                        ENTRYPOINT,
                    ),
                )
                // A check that hangs must not keep the engine alive.
                main.postDelayed({
                    if (!finished) Log.w(TAG, "State check timed out")
                    finish()
                }, TIMEOUT_MS)
            }
        }
    }

    companion object {
        private const val TAG = "StateCheckWorker"
        private const val CHANNEL = "opencar/state_check"
        private const val ENTRYPOINT_LIBRARY =
            "package:open_car_app/background/state_check.dart"
        private const val ENTRYPOINT = "stateCheckMain"
        private const val WORK_NAME = "last-known-state-check-v2"

        // The name the workmanager plugin's job had in earlier builds. Its
        // worker class is gone, so it can only fail: cancelled for good.
        private const val OLD_WORK_NAME = "last-known-state-check"
        private const val TIMEOUT_MS = 60_000L

        /** Schedules the check every 15 minutes with a network, or cancels it. */
        fun schedule(context: Context, enabled: Boolean) {
            val workManager = WorkManager.getInstance(context)
            workManager.cancelUniqueWork(OLD_WORK_NAME)
            if (!enabled) {
                workManager.cancelUniqueWork(WORK_NAME)
                return
            }
            val request = PeriodicWorkRequestBuilder<StateCheckWorker>(15, TimeUnit.MINUTES)
                .setConstraints(
                    Constraints.Builder()
                        .setRequiredNetworkType(NetworkType.CONNECTED)
                        .build(),
                )
                .build()
            workManager.enqueueUniquePeriodicWork(
                WORK_NAME,
                ExistingPeriodicWorkPolicy.KEEP,
                request,
            )
        }
    }
}
