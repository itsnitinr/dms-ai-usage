// Owns live limit data plus lazy, provider-specific local analytics caches.
import QtQuick
import Quickshell
import Quickshell.Io
import qs.Common

Item {
    id: root

    property var claude: null
    property var codex: null
    property int capturedAt: 0
    // "ok" | "expired" | "signed_out", straight from fetch-usage.sh. Kept apart
    // from the claude entry so it still applies once that entry is gone.
    property string claudeAuth: "ok"
    // Separates "no limits yet" from "asked, and there are none". Without it an
    // empty result reads as a spinner that never finishes.
    property bool fetchedOnce: false
    property bool limitsLoading: false
    property int now: Math.floor(Date.now() / 1000)
    // Attempt time, not success time: an offline retry must still push this
    // forward, or the staleness check below would refire every tick.
    property int lastFetchAt: 0

    // Empty on Overview. Selecting a provider tab starts only that provider's
    // local log scan; the periodic refresh then covers only the active tab.
    property string activeProvider: ""
    property var claudeHistory: null
    property var codexHistory: null
    property bool claudeHistoryLoading: false
    property bool codexHistoryLoading: false
    property bool claudeHistoryFailed: false
    property bool codexHistoryFailed: false

    readonly property bool hasData: claude !== null || codex !== null
    // Claude's usage endpoint allows roughly two requests per five minutes and
    // answers a 429 with retry-after: 291. Polling every five minutes sat right
    // on that edge, so any Claude Code session running alongside the bar pushed
    // the poll over it; six minutes leaves the budget room for both.
    readonly property int refreshSeconds: 360
    readonly property string scriptPath:
        decodeURIComponent(Qt.resolvedUrl("fetch-usage.sh").toString().replace(/^file:\/\//, ""))
    readonly property string historyPath:
        decodeURIComponent(Qt.resolvedUrl("fetch-history.sh").toString().replace(/^file:\/\//, ""))
    readonly property string cacheDir:
        (Quickshell.env("XDG_CACHE_HOME") || (Quickshell.env("HOME") + "/.cache"))
    readonly property string cachePath: cacheDir + "/dms-ai-usage.json"
    readonly property string claudeHistoryPath: cacheDir + "/dms-ai-usage-claude-history.json"
    readonly property string codexHistoryPath: cacheDir + "/dms-ai-usage-codex-history.json"

    function formatTokens(n) {
        if (!n)
            return "0"
        if (n >= 1000000000)
            return (n / 1000000000).toFixed(n >= 10000000000 ? 0 : 1) + "B"
        if (n >= 1000000)
            return (n / 1000000).toFixed(n >= 10000000 ? 0 : 1) + "M"
        if (n >= 1000)
            return (n / 1000).toFixed(n >= 10000 ? 0 : 1) + "K"
        return String(n)
    }

    function formatAge(minutes) {
        const clamped = Math.max(1, minutes)
        if (clamped < 60)
            return clamped + "m ago"
        const h = Math.floor(clamped / 60)
        const m = clamped % 60
        return m > 0 ? h + "h " + m + "m ago" : h + "h ago"
    }

    function countdown(reset) {
        const s = reset - now
        if (!reset || s <= 0)
            return "now"
        return formatDuration(s)
    }

    function formatDuration(s) {
        const d = Math.floor(s / 86400)
        const h = Math.floor((s % 86400) / 3600)
        const m = Math.floor((s % 3600) / 60)
        if (d > 0)
            return d + "d " + h + "h"
        if (h > 0)
            return h + "h " + m + "m"
        return Math.max(1, m) + "m"
    }

    // A window that has not been opened yet has no reset time; saying it resets
    // "now" would read as if it had just rolled over.
    function resetLabel(reset) {
        if (!reset)
            return "Window not started"
        if (reset <= now)
            return "Resets now"
        return "Resets in " + countdown(reset)
    }

    function expiryLabel(credit, includeTitle) {
        let left = "No expiry"
        if (credit.expires_at)
            left = credit.expires_at <= now ? "Expiring now" : countdown(credit.expires_at) + " left"
        return includeTitle ? credit.title + " · " + left : left
    }

    // Follows the shell's own clock preference, minus its seconds setting:
    // seconds on a reset that is hours away would be noise.
    function timeFormat() {
        if (SettingsData.use24HourClock)
            return "hh:mm"
        return SettingsData.padHours12Hour ? "hh:mm AP" : "h:mm AP"
    }

    function startOfDay(date) {
        const start = new Date(date)
        start.setHours(0, 0, 0, 0)
        return start.getTime()
    }

    // The wall-clock moment a window reopens, to sit alongside the countdown.
    // Weekly windows land days out, so anything past today carries its weekday;
    // past a week a weekday would name the same day as today, so it takes a
    // date instead. Rounding the day difference keeps the 23- and 25-hour days
    // either side of a daylight-saving change on the right label.
    function resetTime(reset) {
        if (!reset)
            return ""
        const at = new Date(reset * 1000)
        const clock = at.toLocaleTimeString(Qt.locale(), timeFormat())
        const days = Math.round((startOfDay(at) - startOfDay(new Date(now * 1000)))
                                / 86400000)
        if (days <= 0)
            return clock
        if (days < 7)
            return at.toLocaleDateString(Qt.locale(), "ddd") + " " + clock
        return at.toLocaleDateString(Qt.locale(), "d MMM") + " " + clock
    }

    // Where a window is heading, by straight-line extrapolation: the share of it
    // used so far against the share of its time gone. Returns null when there is
    // no window to measure against, which is a Codex bucket with no stated
    // length, a cache from before window_secs existed, or a window not yet open.
    //
    //   timeFrac  how far through its window the clock is, 0..1, for the tick
    //   text      the warning line, empty unless the window runs out early
    //   warn      true when the projection runs out before the reset
    //
    // A healthy forecast gets no text at all. The tick already shows it, and a
    // line under every meter saying all is well crowded the popout for nothing.
    //
    // The usage figure is as of the fetch, so elapsed time is measured to the
    // fetch as well. A carried-forward entry has had no chance to climb since it
    // was read, and dividing it by the time up to now would understate the rate.
    function pace(limit, capturedAt) {
        const win = limit?.window_secs || 0
        const reset = limit?.resets_at || 0
        if (win <= 0 || reset <= now)
            return null
        const start = reset - win
        const result = {
            timeFrac: Math.max(0, Math.min(1, (now - start) / win)),
            text: "",
            warn: false
        }
        if (limit.pct >= 100) {
            result.text = "Limit reached"
            result.warn = true
            return result
        }
        // A few minutes into a window, one prompt reads as a rate that would
        // empty the week by lunchtime. Wait for a twentieth of the window (and
        // never less than a quarter hour) before extrapolating anything.
        const elapsed = (capturedAt || now) - start
        if (limit.pct <= 0 || elapsed < Math.max(900, win * 0.05))
            return result
        const runsOutAt = start + elapsed * 100 / limit.pct
        if (runsOutAt < reset) {
            result.text = "At this pace, out by " + resetTime(Math.max(runsOutAt, now))
                          + " · " + formatDuration(reset - runsOutAt) + " before reset"
            result.warn = true
        }
        return result
    }

    function minutesSince(ts) {
        return ts ? Math.max(0, Math.floor((now - ts) / 60)) : -1
    }

    // Credit amounts arrive as minor units with their own exponent (858 with
    // exponent 2 is $8.58), so the exponent decides the decimal places rather
    // than the locale: a currency that has none (JPY) must not be handed two.
    // Falls back to the bare code for a currency with no symbol here, since
    // "1200 CHF" reads correctly and "$1200" would not.
    readonly property var currencySymbols: ({
        "USD": "$", "EUR": "€", "GBP": "£", "JPY": "¥",
        "INR": "₹", "CAD": "CA$", "AUD": "A$"
    })

    function formatMoney(minor, currency, exponent) {
        const places = Math.max(0, exponent === undefined || exponent === null
                                   ? 2 : exponent)
        const amount = (minor || 0) / Math.pow(10, places)
        const symbol = currencySymbols[currency || "USD"]
        return symbol ? symbol + amount.toFixed(places)
                      : amount.toFixed(places) + " " + (currency || "")
    }

    // A fraction when there is a cap to be a fraction of. An account with
    // credits enabled and no cap has only an amount to report, and pairing it
    // with a percentage of nothing would invent a limit that does not exist.
    function spendAmount(spend) {
        if (!spend)
            return ""
        const used = formatMoney(spend.used_minor, spend.currency, spend.exponent)
        if (!spend.limit_minor || spend.limit_minor <= 0)
            return used + " used"
        return used + " of "
               + formatMoney(spend.limit_minor, spend.currency, spend.exponent)
    }

    // A provider whose entry predates the snapshot holding it was carried
    // forward from an earlier fetch because this one failed. Checking wall-clock
    // age as well catches total-failure caches (offline or single-provider 429)
    // where capturedAt itself stopped advancing, while keeping a healthy
    // provider reading "live" for the whole refresh interval plus a short grace.
    function freshness(snapshot) {
        if (!snapshot)
            return "unavailable"
        const ts = snapshot.captured_at || 0
        if (ts <= 0)
            return "live"
        if (ts >= capturedAt && (now - ts) < refreshSeconds + 60)
            return "live"
        return formatAge(Math.max(1, minutesSince(ts)))
    }

    // Claude's access token lapses on a timer that only the CLI resets, so the
    // everyday reason its limits go missing is neither an outage nor an absent
    // install. Name the state instead, and say the thing that ends it.
    function authLabel(provider) {
        if (provider !== "claude" || claudeAuth === "ok")
            return ""
        return claudeAuth === "expired" ? "token expired" : "signed out"
    }

    function authNote(provider) {
        if (provider !== "claude" || claudeAuth === "ok")
            return ""
        return claudeAuth === "expired"
            ? "Claude's access token expired. Start a Claude Code session to renew it."
            : "Not signed in to Claude Code."
    }

    function historyFor(provider) {
        return provider === "claude" ? claudeHistory : codexHistory
    }

    function historyLoading(provider) {
        return provider === "claude" ? claudeHistoryLoading : codexHistoryLoading
    }

    function historyFailed(provider) {
        return provider === "claude" ? claudeHistoryFailed : codexHistoryFailed
    }

    function historyStale(provider) {
        const history = historyFor(provider)
        return history !== null && now - (history.captured_at || 0) > refreshSeconds * 2
    }

    // Threshold alerts are the script's job, not this file's: it is the one
    // place that knows a fetch actually happened, and it compares against the
    // cache on disk, so several bars on several screens produce one alert
    // between them instead of one each. The thresholds and enabled providers
    // ride along from the widget rather than being declared a second time.
    property bool notifyThresholds: true
    property int warnPct: 70
    property int critPct: 90
    property bool showClaude: true
    property bool showCodex: true

    function notifyProvidersArg() {
        const enabled = []
        if (showClaude)
            enabled.push("claude")
        if (showCodex)
            enabled.push("codex")
        return enabled.length > 0 ? enabled.join(",") : "none"
    }

    function applyLimits(raw) {
        if (!raw || !raw.trim())
            return false
        try {
            const o = JSON.parse(raw)
            root.capturedAt = o.captured_at || 0
            root.claude = o.claude || null
            root.codex = o.codex || null
            // A cache written before this field existed is not evidence of
            // trouble, so absence reads as "ok" and the display is unchanged.
            root.claudeAuth = o.claude_auth || "ok"
            root.now = Math.floor(Date.now() / 1000)
            return true
        } catch (e) {
            console.warn("aiUsage: bad limits cache:", e)
            return false
        }
    }

    function applyHistory(provider, raw) {
        if (!raw || !raw.trim())
            return false
        try {
            const o = JSON.parse(raw)
            if (o.provider !== provider || !Array.isArray(o.hourly)
                    || !Array.isArray(o.daily) || !Array.isArray(o.models))
                throw new Error("unexpected " + provider + " history schema")
            if (provider === "claude")
                root.claudeHistory = o
            else
                root.codexHistory = o
            root.now = Math.floor(Date.now() / 1000)
            return true
        } catch (e) {
            console.warn("aiUsage: bad " + provider + " history cache:", e)
            return false
        }
    }

    function refreshLimits(force) {
        lastFetchAt = Math.floor(Date.now() / 1000)
        limitsLoading = true
        const args = ["sh", scriptPath,
                      notifyThresholds ? "--notify" : "--no-notify",
                      "--warn", String(warnPct), "--crit", String(critPct),
                      "--notify-providers", notifyProvidersArg()]
        if (force)
            args.push("--force")
        Proc.runCommand("aiUsage.fetch", args, function (stdout) {
            root.limitsLoading = false
            // Parse stdout directly before marking fetchedOnce so a cold cache
            // never waits on FileView detecting initial file creation or flashes
            // the pill away while an async reload is still in flight.
            if (!root.applyLimits(stdout))
                cacheFile.reload()
            root.fetchedOnce = true
        }, 100, 20000)
    }

    function refreshHistory(provider, force) {
        if (provider !== "claude" && provider !== "codex")
            return
        if (!force && historyLoading(provider))
            return

        if (provider === "claude") {
            claudeHistoryLoading = true
            claudeHistoryFailed = false
        } else {
            codexHistoryLoading = true
            codexHistoryFailed = false
        }

        const args = ["sh", historyPath]
        if (force)
            args.push("--force")
        args.push(provider)

        Proc.runCommand("aiUsage.history." + provider, args, function (stdout, exitCode) {
            if (exitCode === 0 && !root.applyHistory(provider, stdout)) {
                if (provider === "claude")
                    claudeHistoryFile.reload()
                else
                    codexHistoryFile.reload()
            }
            if (provider === "claude") {
                root.claudeHistoryLoading = false
                root.claudeHistoryFailed = (exitCode !== 0)
            } else {
                root.codexHistoryLoading = false
                root.codexHistoryFailed = (exitCode !== 0)
            }
        }, 100, 30000)
    }

    // Whether the popout is actually on screen. The limits fetch is cheap and
    // feeds the bar pill, so it runs regardless; scanning session logs for a
    // chart nobody is looking at is not, so analytics stop when the popout does.
    property bool popoutVisible: false

    function refresh(force) {
        refreshLimits(!!force)
        if (popoutVisible && activeProvider !== "")
            refreshHistory(activeProvider, !!force)
    }

    onActiveProviderChanged: {
        if (activeProvider !== "") {
            now = Math.floor(Date.now() / 1000)
            refreshHistory(activeProvider, false)
        }
    }

    // Re-opening on a provider tab picks up whatever it missed while hidden. The
    // script's own cache window keeps a quick close/open from rescanning.
    onPopoutVisibleChanged: {
        if (popoutVisible) {
            now = Math.floor(Date.now() / 1000)
            if (activeProvider !== "")
                refreshHistory(activeProvider, false)
        }
    }

    Component.onCompleted: refreshLimits(false)

    // Refreshes hang off a wall-clock check rather than a refreshSeconds Timer
    // because Qt timers run on a monotonic clock that pauses while the machine
    // is suspended. Comparing a local timestamp keeps suspend-resume snappy
    // without mutating `now` every second, so hidden popout bindings and
    // Repeater models stay quiet when nothing displays seconds.
    Timer {
        interval: 2000
        running: true
        repeat: true
        onTriggered: {
            const ts = Math.floor(Date.now() / 1000)
            if (root.popoutVisible
                    && Math.floor(ts / 60) !== Math.floor(root.now / 60))
                root.now = ts
            const elapsed = ts - root.lastFetchAt
            if (elapsed >= root.refreshSeconds || elapsed < 0)
                root.refresh(false)
        }
    }

    FileView {
        id: cacheFile
        path: root.cachePath
        watchChanges: true

        onLoaded: root.applyLimits(cacheFile.text())
        onFileChanged: reload()
    }

    FileView {
        id: claudeHistoryFile
        path: root.claudeHistoryPath
        watchChanges: true

        onLoaded: root.applyHistory("claude", claudeHistoryFile.text())
        onFileChanged: reload()
    }

    FileView {
        id: codexHistoryFile
        path: root.codexHistoryPath
        watchChanges: true

        onLoaded: root.applyHistory("codex", codexHistoryFile.text())
        onFileChanged: reload()
    }
}
