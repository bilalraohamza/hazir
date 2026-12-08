package com.rao.budget_app

import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(
            flutterEngine.dartExecutor.binaryMessenger,
            DueReminderWork.CHANNEL,
        ).setMethodCallHandler { call, result ->
            when (call.method) {
                "enqueue" -> {
                    DueReminderWork.setRefill(applicationContext, call.arguments == true)
                    DueReminderWork.enqueue(applicationContext)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }
}
