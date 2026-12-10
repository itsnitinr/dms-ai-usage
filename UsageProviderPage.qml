// One provider's limits and local token analytics page.
import QtQuick
import qs.Common
import qs.Widgets

Column {
    id: root

    property var usageData: null
    property string providerKey: ""
    property string providerName: ""
    property url providerIcon: ""
    property color providerColor: Theme.primary
    // Passed down rather than minted here so the graph is recompiled once per
    // plugin reload, not once per page instantiation. See AiUsageWidget.qml.
    property string reloadToken: ""

    readonly property var snapshot:
        providerKey === "claude" ? (usageData?.claude ?? null)
                                 : (usageData?.codex ?? null)
    readonly property string plan: snapshot?.plan ?? ""
    readonly property string freshness: usageData ? usageData.freshness(snapshot) : "unavailable"
    // Both empty unless this provider's sign-in is what is missing.
    readonly property string authLabel: usageData ? usageData.authLabel(providerKey) : ""
    readonly property string authNote: usageData ? usageData.authNote(providerKey) : ""
    readonly property var limits: snapshot?.limits ?? []
    // Overage credits, for a provider and account that have them. Unfiltered by
    // showClaude so the Claude tab always stays complete for direct inspection.
    readonly property var spend: providerKey === "claude" ? (snapshot?.spend ?? null) : null
    // Free limit resets the account holds, soonest expiry first. Codex only.
    readonly property var resets: providerKey === "codex" ? (snapshot?.resets ?? null) : null
    readonly property var history: usageData ? usageData.historyFor(providerKey) : null
    readonly property bool historyLoading: usageData ? usageData.historyLoading(providerKey) : false
    readonly property bool historyFailed: usageData ? usageData.historyFailed(providerKey) : false
    readonly property bool historyStale: usageData ? usageData.historyStale(providerKey) : false
    readonly property int now: usageData?.now ?? Math.floor(Date.now() / 1000)

    readonly property var hourly: history?.hourly ?? []
    readonly property var daily: history?.daily ?? []
    readonly property var models: history?.models ?? []
    readonly property real dailyPeak: maximum(daily)
    readonly property real modelPeak: maximum(models)
    readonly property real weeklyTotal: total(daily)
    readonly property real preferredHeight: childrenRect.y + childrenRect.height
    // A snapshot can be carried forward for up to an hour, and a credit that
    // lapsed in that hour is no longer one the account can spend.
    readonly property var liveResets: (resets ?? []).filter(
        credit => !credit.expires_at || credit.expires_at > now)
    // Every reset granted so far is a "Full reset", and four rows saying so
    // bury the dates. The title earns its place only once there is a second
    // kind to tell apart.
    readonly property bool resetTitlesVary:
        liveResets.some(credit => credit.title !== liveResets[0].title)

    spacing: Theme.spacingL
    topPadding: Theme.spacingS

    function maximum(rows) {
        let value = 0
        for (let i = 0; i < rows.length; i++)
            value = Math.max(value, rows[i].tokens || 0)
        return value
    }

    function total(rows) {
        let value = 0
        for (let i = 0; i < rows.length; i++)
            value += rows[i].tokens || 0
        return value
    }

    function formatTokens(n) {
        return usageData ? usageData.formatTokens(n) : "0"
    }

    function spendAmount(value) {
        return usageData ? usageData.spendAmount(value) : ""
    }

    function resetLabel(reset) {
        return usageData ? usageData.resetLabel(reset) : ""
    }

    function resetTime(reset) {
        return usageData ? usageData.resetTime(reset) : ""
    }

    function pace(limit, capturedAt) {
        return usageData ? usageData.pace(limit, capturedAt) : null
    }

    function expiryLabel(credit) {
        return usageData ? usageData.expiryLabel(credit, resetTitlesVary) : ""
    }

    // Local midnight, recomputed from `now` so a popout left open across
    // midnight moves the "Today" row with the clock instead of leaving it on
    // yesterday's bar until the next history scan lands.
    readonly property int todayStart: {
        const day = new Date(now * 1000)
        day.setHours(0, 0, 0, 0)
        return Math.floor(day.getTime() / 1000)
    }

    // By date rather than by position: the last bucket is only today for as
    // long as the scan that produced it is current.
    function isToday(epoch) {
        return epoch === todayStart
    }

    function dayLabel(epoch) {
        if (isToday(epoch))
            return "Today"
        return new Date(epoch * 1000).toLocaleDateString(Qt.locale(), "ddd")
    }

    // Model ids arrive hyphenated with the version split across segments
    // (`claude-sonnet-4-5-20250929`, `gpt-5-codex`), so a plain title-case of
    // every segment renders "Claude Sonnet 4 5 20250929". Rejoin the numeric
    // run into one version instead and title-case the words around it. The
    // trailing eight-digit date is a build stamp rather than part of the name,
    // and the `claude-` prefix only repeats the provider heading above.
    function modelLabel(value) {
        if (!value || value === "Unknown")
            return "Unknown model"

        const parts = String(value).replace(/^claude-/, "")
                                   .replace(/-\d{8}$/, "").split("-")
        const words = []
        let version = []

        function flushVersion() {
            if (version.length === 0)
                return
            // "GPT-5.1" carries its version on a hyphen; every other family
            // spaces it off ("Sonnet 4.5").
            const joined = version.join(".")
            if (words.length > 0 && words[words.length - 1] === "GPT")
                words[words.length - 1] += "-" + joined
            else
                words.push(joined)
            version = []
        }

        for (let i = 0; i < parts.length; i++) {
            const part = parts[i]
            if (part.length === 0)
                continue
            if (/^\d/.test(part)) {
                version.push(part)
                continue
            }
            flushVersion()
            words.push(part === "gpt" ? "GPT"
                                      : part.charAt(0).toUpperCase() + part.slice(1))
        }
        flushVersion()

        return words.length > 0 ? words.join(" ") : "Unknown model"
    }

    function historyCaption() {
        if (!history)
            return historyLoading ? "Reading local session history…" : "No local analytics available"
        const age = Math.max(0, Math.floor((now - (history.captured_at || 0)) / 60))
        let freshnessText = age <= 0
            ? "updated now"
            : "updated " + (usageData ? usageData.formatAge(age) : age + "m ago")
        if (historyFailed)
            freshnessText += " · refresh failed"
        else if (historyStale)
            freshnessText += " · stale"
        return "Local session tokens · " + freshnessText
    }

    component SectionTitle: StyledText {
        font.pixelSize: Theme.fontSizeSmall
        font.weight: Font.Bold
        font.capitalization: Font.AllUppercase
        font.letterSpacing: 0.6
        color: Theme.surfaceTextMedium
    }

    component Rule: Rectangle {
        width: root.width
        height: 1
        color: Theme.outlineLight
    }

    Item {
        width: parent.width
        height: Math.max(Theme.iconSize + 2, providerTitle.implicitHeight)

        DankSVGIcon {
            id: providerIconItem
            source: root.providerIcon
            size: Theme.iconSize + 2
            anchors.left: parent.left
            anchors.verticalCenter: parent.verticalCenter
        }
        StyledText {
            id: providerTitle
            anchors.left: providerIconItem.right
            anchors.leftMargin: Theme.spacingS
            anchors.verticalCenter: parent.verticalCenter
            text: root.providerName
            color: Theme.surfaceText
            font.pixelSize: Theme.fontSizeLarge
            font.weight: Font.Bold
        }
        StyledText {
            id: headerFreshness
            anchors.right: parent.right
            anchors.verticalCenter: parent.verticalCenter
            text: root.limits.length > 0 ? root.freshness
                                         : (root.authLabel || "unavailable")
            color: Theme.surfaceTextMedium
            font.pixelSize: Theme.fontSizeSmall
        }
        StyledText {
            anchors.left: providerTitle.right
            anchors.leftMargin: Theme.spacingS
            anchors.right: headerFreshness.left
            anchors.rightMargin: Theme.spacingS
            anchors.verticalCenter: parent.verticalCenter
            text: root.plan
            visible: text.length > 0
            elide: Text.ElideRight
            color: Theme.surfaceTextMedium
            font.pixelSize: Theme.fontSizeSmall
        }
    }

    Column {
        width: parent.width
        spacing: Theme.spacingM

        SectionTitle { text: "Limits" }

        Column {
            width: parent.width
            spacing: Theme.spacingM

            Repeater {
                model: root.limits

                delegate: Column {
                    id: limitRow
                    required property var modelData
                    readonly property var pace: root.pace(modelData, root.snapshot?.captured_at)
                    width: parent.width
                    spacing: Theme.spacingXXS

                    Item {
                        width: parent.width
                        height: limitName.implicitHeight

                        StyledText {
                            id: limitPct
                            anchors.right: parent.right
                            text: modelData.pct + "% used"
                            color: root.providerColor
                            font.pixelSize: Theme.fontSizeSmall
                            font.weight: Font.Medium
                        }
                        StyledText {
                            id: limitName
                            anchors.left: parent.left
                            anchors.right: limitPct.left
                            anchors.rightMargin: Theme.spacingS
                            elide: Text.ElideRight
                            text: modelData.label
                            color: Theme.surfaceText
                            font.pixelSize: Theme.fontSizeSmall
                        }
                    }

                    Rectangle {
                        width: parent.width
                        height: 5
                        radius: height / 2
                        color: Theme.surfaceVariant

                        Rectangle {
                            width: parent.width * Math.max(0, Math.min(1, modelData.pct / 100))
                            height: parent.height
                            radius: parent.radius
                            color: root.providerColor

                            Behavior on width {
                                NumberAnimation { duration: Theme.shortDuration; easing.type: Easing.OutCubic }
                            }
                        }

                        // Where the window's clock stands. Fill reaching past
                        // this line is running ahead of an even pace.
                        Rectangle {
                            visible: limitRow.pace !== null
                            width: 2
                            height: parent.height + 4
                            radius: 1
                            anchors.verticalCenter: parent.verticalCenter
                            x: parent.width * (limitRow.pace?.timeFrac ?? 0) - width / 2
                            color: Theme.surfaceText
                            opacity: 0.6
                        }
                    }

                    Item {
                        width: parent.width
                        height: resetText.implicitHeight

                        StyledText {
                            id: resetClock
                            anchors.right: parent.right
                            text: root.resetTime(modelData.resets_at)
                            color: Theme.surfaceVariantText
                            font.pixelSize: Theme.fontSizeSmall
                        }
                        StyledText {
                            id: resetText
                            anchors.left: parent.left
                            anchors.right: resetClock.left
                            anchors.rightMargin: Theme.spacingS
                            elide: Text.ElideRight
                            text: root.resetLabel(modelData.resets_at)
                            color: Theme.surfaceVariantText
                            font.pixelSize: Theme.fontSizeSmall
                        }
                    }

                    StyledText {
                        width: parent.width
                        visible: text.length > 0
                        text: limitRow.pace?.text ?? ""
                        elide: Text.ElideRight
                        color: Theme.warning
                        font.pixelSize: Theme.fontSizeSmall
                    }
                }
            }

            // Below the windows it backs up: the meters above say when this
            // provider stops, this one says what carrying on past that costs.
            Column {
                id: credits

                readonly property bool capped: (root.spend?.limit_minor ?? 0) > 0
                readonly property bool reached: root.spend?.limit_reached ?? false
                readonly property color meterColor:
                    reached ? Theme.error : root.providerColor

                width: parent.width
                visible: root.spend !== null
                spacing: Theme.spacingXXS

                Item {
                    width: parent.width
                    height: creditsLabel.implicitHeight

                    StyledText {
                        id: creditsPct
                        anchors.right: parent.right
                        // Without a cap there is no fraction to state, and a
                        // percentage of nothing would invent one.
                        visible: credits.capped
                        text: (root.spend?.pct ?? 0) + "% used"
                        color: credits.meterColor
                        font.pixelSize: Theme.fontSizeSmall
                        font.weight: Font.Medium
                    }
                    StyledText {
                        id: creditsLabel
                        anchors.left: parent.left
                        anchors.right: credits.capped ? creditsPct.left : parent.right
                        anchors.rightMargin: credits.capped ? Theme.spacingS : 0
                        elide: Text.ElideRight
                        text: "Credits"
                        color: Theme.surfaceText
                        font.pixelSize: Theme.fontSizeSmall
                    }
                }

                Rectangle {
                    width: parent.width
                    height: 5
                    radius: height / 2
                    visible: credits.capped
                    color: Theme.surfaceVariant

                    Rectangle {
                        width: parent.width
                               * Math.max(0, Math.min(1, (root.spend?.pct ?? 0) / 100))
                        height: parent.height
                        radius: parent.radius
                        color: credits.meterColor

                        Behavior on width {
                            NumberAnimation { duration: Theme.shortDuration; easing.type: Easing.OutCubic }
                        }
                    }
                }

                Item {
                    width: parent.width
                    height: creditsAmount.implicitHeight

                    StyledText {
                        id: creditsReached
                        anchors.right: parent.right
                        visible: credits.reached
                        text: "Limit reached"
                        color: Theme.error
                        font.pixelSize: Theme.fontSizeSmall
                    }
                    StyledText {
                        id: creditsAmount
                        anchors.left: parent.left
                        anchors.right: credits.reached ? creditsReached.left : parent.right
                        anchors.rightMargin: credits.reached ? Theme.spacingS : 0
                        elide: Text.ElideRight
                        text: root.spendAmount(root.spend)
                        color: Theme.surfaceVariantText
                        font.pixelSize: Theme.fontSizeSmall
                    }
                }
            }
        }

        StyledText {
            width: parent.width
            // The note outlives the numbers in both directions. It shows over an
            // empty section, and it shows under limits that are still on screen
            // only because they were carried forward, which is exactly when a
            // reader wants to know why the percentages stopped moving.
            visible: text.length > 0
            text: root.authNote
                  || (root.limits.length === 0
                      ? "No live limit data for this provider." : "")
            color: Theme.surfaceVariantText
            font.pixelSize: Theme.fontSizeSmall
            wrapMode: Text.WordWrap
        }
    }

    // Held apart from the limits rather than among them: a reset is not a
    // window filling up but a way to empty one early, and what it runs out of
    // is calendar time.
    Column {
        width: parent.width
        visible: root.liveResets.length > 0
        spacing: Theme.spacingS

        Item {
            width: parent.width
            height: resetsTitle.implicitHeight
            SectionTitle { id: resetsTitle; anchors.left: parent.left; text: "Resets" }
            StyledText {
                anchors.right: parent.right
                text: root.liveResets.length + " available"
                color: Theme.surfaceTextMedium
                font.pixelSize: Theme.fontSizeSmall
            }
        }

        Repeater {
            model: root.liveResets

            delegate: Item {
                required property var modelData
                width: parent.width
                height: expiryText.implicitHeight

                StyledText {
                    id: expiryTime
                    anchors.right: parent.right
                    text: root.resetTime(modelData.expires_at)
                    color: Theme.surfaceVariantText
                    font.pixelSize: Theme.fontSizeSmall
                }
                StyledText {
                    id: expiryText
                    anchors.left: parent.left
                    anchors.right: expiryTime.left
                    anchors.rightMargin: Theme.spacingS
                    elide: Text.ElideRight
                    text: root.expiryLabel(modelData)
                    color: Theme.surfaceText
                    font.pixelSize: Theme.fontSizeSmall
                }
            }
        }
    }

    Rule { visible: root.history !== null || root.historyLoading || root.historyFailed }

    Column {
        width: parent.width
        visible: root.history !== null
        spacing: Theme.spacingM

        SectionTitle { text: "Hourly usage" }

        Loader {
            id: hourlyLoader
            width: parent.width
            source: Qt.resolvedUrl("UsageGraph.qml" + root.reloadToken)
        }
        Binding {
            target: hourlyLoader.item
            when: hourlyLoader.item !== null
            property: "seriesKey"
            value: root.providerKey
        }
        Binding {
            target: hourlyLoader.item
            when: hourlyLoader.item !== null
            property: "buckets"
            value: root.hourly
        }
        Binding {
            target: hourlyLoader.item
            when: hourlyLoader.item !== null
            property: "barColor"
            value: root.providerColor
        }
    }

    Rule { visible: root.history !== null }

    Column {
        width: parent.width
        visible: root.history !== null
        spacing: Theme.spacingM

        Item {
            width: parent.width
            height: dailyTitle.implicitHeight
            SectionTitle { id: dailyTitle; anchors.left: parent.left; text: "Tokens by day" }
            StyledText {
                anchors.right: parent.right
                text: root.formatTokens(root.weeklyTotal) + " / 7 days"
                color: Theme.surfaceTextMedium
                font.pixelSize: Theme.fontSizeSmall
            }
        }

        Column {
            width: parent.width

            Repeater {
                model: root.daily

                delegate: Item {
                    required property var modelData
                    readonly property bool today: root.isToday(modelData.start)
                    width: parent.width
                    height: 24

                    StyledText {
                        id: dayName
                        anchors.left: parent.left
                        anchors.verticalCenter: parent.verticalCenter
                        width: 48
                        text: root.dayLabel(modelData.start)
                        color: today ? Theme.surfaceText : Theme.surfaceTextMedium
                        font.pixelSize: Theme.fontSizeSmall
                        font.weight: today ? Font.Bold : Font.Normal
                    }
                    StyledText {
                        id: dayValue
                        anchors.right: parent.right
                        anchors.verticalCenter: parent.verticalCenter
                        width: 64
                        horizontalAlignment: Text.AlignRight
                        text: root.formatTokens(modelData.tokens)
                        color: Theme.surfaceText
                        font.pixelSize: Theme.fontSizeSmall
                        font.weight: Font.Medium
                    }
                    Rectangle {
                        anchors.left: dayName.right
                        anchors.leftMargin: Theme.spacingS
                        anchors.right: dayValue.left
                        anchors.rightMargin: Theme.spacingS
                        anchors.verticalCenter: parent.verticalCenter
                        height: 5
                        radius: height / 2
                        color: Theme.surfaceVariant

                        Rectangle {
                            width: parent.width * (modelData.tokens || 0) / Math.max(1, root.dailyPeak)
                            height: parent.height
                            radius: parent.radius
                            color: root.providerColor
                        }
                    }
                }
            }
        }
    }

    Rule { visible: root.history !== null }

    Column {
        width: parent.width
        visible: root.history !== null
        spacing: Theme.spacingS

        SectionTitle { text: "Tokens by model · 7 days" }

        Column {
            width: parent.width
            spacing: Theme.spacingS

            Repeater {
                model: root.models

                delegate: Item {
                    required property var modelData
                    width: parent.width
                    height: 30

                    Rectangle {
                        anchors.fill: parent
                        radius: Theme.cornerRadius
                        color: Theme.surfaceVariant
                    }
                    Rectangle {
                        width: parent.width * (modelData.tokens || 0) / Math.max(1, root.modelPeak)
                        height: parent.height
                        radius: Theme.cornerRadius
                        color: Theme.withAlpha(root.providerColor, 0.22)
                    }
                    StyledText {
                        id: modelTokens
                        anchors.right: parent.right
                        anchors.rightMargin: Theme.spacingS
                        anchors.verticalCenter: parent.verticalCenter
                        text: root.formatTokens(modelData.tokens)
                        color: Theme.surfaceText
                        font.pixelSize: Theme.fontSizeSmall
                        font.weight: Font.Medium
                    }
                    StyledText {
                        anchors.left: parent.left
                        anchors.leftMargin: Theme.spacingS
                        anchors.right: modelTokens.left
                        anchors.rightMargin: Theme.spacingS
                        anchors.verticalCenter: parent.verticalCenter
                        elide: Text.ElideRight
                        text: root.modelLabel(modelData.model)
                        color: Theme.surfaceText
                        font.pixelSize: Theme.fontSizeSmall
                    }
                }
            }
        }

        StyledText {
            visible: root.models.length === 0
            text: "No model-attributed local usage in this window."
            color: Theme.surfaceVariantText
            font.pixelSize: Theme.fontSizeSmall
        }
    }

    StyledText {
        width: parent.width
        text: root.historyCaption()
        color: root.historyFailed || root.historyStale ? Theme.warning : Theme.surfaceVariantText
        font.pixelSize: Theme.fontSizeSmall
        wrapMode: Text.WordWrap
    }
}
