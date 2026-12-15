package com.gymmane.app

import android.appwidget.AppWidgetManager
import android.content.Context
import android.content.SharedPreferences
import android.widget.RemoteViews

class StatsWidgetProvider : RefreshingWidgetProvider() {
    override fun onUpdate(
        context: Context,
        appWidgetManager: AppWidgetManager,
        appWidgetIds: IntArray,
        widgetData: SharedPreferences
    ) {
        appWidgetIds.forEach { widgetId ->
            val views = RemoteViews(context.packageName, R.layout.widget_stats).apply {
                bindThemedImage(context, widgetData, "stats_img", R.drawable.preview_stats)
                bindCard(widgetData)
            }
            appWidgetManager.updateAppWidget(widgetId, views)
        }
    }
}
