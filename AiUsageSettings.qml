import QtQuick
import qs.Common
import qs.Widgets
import qs.Modules.Plugins

PluginSettings {
    pluginId: "aiUsage"

    ToggleSetting {
        settingKey: "showClaude"
        label: "Show Claude Code"
        description: "5-hour and weekly subscription limits"
        defaultValue: true
    }

    ToggleSetting {
        settingKey: "showCodex"
        label: "Show Codex"
        description: "Live subscription limits from Codex App Server"
        defaultValue: true
    }

    SelectionSetting {
        settingKey: "barDisplay"
        label: "Bar pill contents"
        description: "The percentage shown is the highest across everything enabled"
        defaultValue: "icon"
        options: [
            {"label": "Icon only", "value": "icon"},
            {"label": "Icon and percentage", "value": "iconValue"},
            {"label": "Percentage only", "value": "value"}
        ]
    }

    ToggleSetting {
        settingKey: "tintBarIcon"
        label: "Tint the bar icon by usage"
        description: "Amber at the warning threshold, red at critical. Off keeps the normal bar text color."
        defaultValue: true
    }

    ToggleSetting {
        settingKey: "notifyThresholds"
        label: "Notify at usage thresholds"
        description: "Once per window as a limit passes the warning and critical thresholds"
        defaultValue: true
    }

    SelectionSetting {
        settingKey: "warnPct"
        label: "Warning threshold"
        description: "Amber bar color and normal notification level"
        defaultValue: "70"
        options: [
            {"label": "50%", "value": "50"},
            {"label": "60%", "value": "60"},
            {"label": "70%", "value": "70"},
            {"label": "75%", "value": "75"},
            {"label": "80%", "value": "80"},
            {"label": "85%", "value": "85"}
        ]
    }

    SelectionSetting {
        settingKey: "critPct"
        label: "Critical threshold"
        description: "Red bar color and critical notification level"
        defaultValue: "90"
        options: [
            {"label": "75%", "value": "75"},
            {"label": "80%", "value": "80"},
            {"label": "85%", "value": "85"},
            {"label": "90%", "value": "90"},
            {"label": "95%", "value": "95"}
        ]
    }

    ToggleSetting {
        settingKey: "tintOnSpend"
        label: "Count credit spend in the bar tint"
        description: "Let Claude usage credits warn the bar too, not just rate limits"
        defaultValue: false
    }
}
