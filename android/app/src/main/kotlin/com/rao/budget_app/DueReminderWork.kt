package com.rao.budget_app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import androidx.work.CoroutineWorker
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import androidx.work.workDataOf
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.dart.DartExecutor
import io.flutter.plugin.common.MethodChannel
import java.util.TimeZone
import java.util.concurrent.TimeUnit
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

internal object DueReminderWork {
    const val CHANNEL = "hazir/upcoming_reminders"
    const val RECOVERY = "recovery"
    private const val CHAIN = "upcoming-reminder-reconciliation"
    private const val DAILY = "upcoming-reminder-refill"

    fun enqueue(context: Context, recovery: Boolean = false) =
        WorkManager.getInstance(context).enqueueUniqueWork(
            CHAIN,
            ExistingWorkPolicy.APPEND_OR_REPLACE,
            OneTimeWorkRequestBuilder<DueReminderWorker>()
                .setInputData(workDataOf(RECOVERY to recovery))
                .build(),
        )

    fun setRefill(context: Context, enabled: Boolean) {
        val manager = WorkManager.getInstance(context)
        if (enabled) {
            manager.enqueueUniquePeriodicWork(
                DAILY,
                ExistingPeriodicWorkPolicy.KEEP,
                PeriodicWorkRequestBuilder<DueReminderRefillWorker>(1, TimeUnit.DAYS)
                    .setInitialDelay(1, TimeUnit.DAYS)
                    .build(),
            )
        } else {
            manager.cancelUniqueWork(DAILY)
        }
    }
}

class DueReminderRecoveryReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        when (intent.action) {
            Intent.ACTION_BOOT_COMPLETED, Intent.ACTION_MY_PACKAGE_REPLACED,
            Intent.ACTION_TIME_CHANGED, Intent.ACTION_TIMEZONE_CHANGED -> {
                val pending = goAsync()
                try {
                    val queued = DueReminderWork.enqueue(context, recovery = true).result
                    queued.addListener({ pending.finish() }, { command -> command.run() })
                } catch (error: RuntimeException) {
                    pending.finish()
                    throw error
                }
            }
        }
    }
}

class DueReminderRefillWorker(context: Context, parameters: WorkerParameters) :
    Worker(context, parameters) {
    override fun doWork(): Result {
        DueReminderWork.enqueue(applicationContext).result.get()
        return Result.success()
    }
}

class DueReminderWorker(context: Context, parameters: WorkerParameters) :
    CoroutineWorker(context, parameters) {

    override suspend fun doWork(): Result = withContext(Dispatchers.Main) {
        val loader = FlutterInjector.instance().flutterLoader()
        loader.startInitialization(applicationContext)
        loader.ensureInitializationComplete(applicationContext, null)
        val engine = FlutterEngine(applicationContext)
        val finished = CompletableDeferred<Boolean>()
        val channel = MethodChannel(engine.dartExecutor.binaryMessenger, DueReminderWork.CHANNEL)
        try {
            channel.setMethodCallHandler { call, result ->
                when (call.method) {
                    "start" -> result.success(
                        mapOf(
                            "recovery" to inputData.getBoolean(DueReminderWork.RECOVERY, false),
                            "timeZone" to TimeZone.getDefault().id,
                        ),
                    )
                    "refill" -> {
                        DueReminderWork.setRefill(applicationContext, call.arguments == true)
                        result.success(null)
                    }
                    "finished" -> {
                        result.success(null)
                        finished.complete(call.arguments == true)
                    }
                    else -> result.notImplemented()
                }
            }
            engine.dartExecutor.executeDartEntrypoint(
                DartExecutor.DartEntrypoint(loader.findAppBundlePath(), "reconcileDueReminders"),
            )
            if (withTimeoutOrNull(90_000) { finished.await() } == true) {
                Result.success()
            } else {
                Result.retry()
            }
        } finally {
            channel.setMethodCallHandler(null)
            engine.destroy()
        }
    }
}
