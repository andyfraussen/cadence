import Foundation
import LocalAuthentication
import Security
import SQLite3

@main
struct Tests {
    static func main() async throws {
        var assertions = 0
        let now = ISO8601DateFormatter().date(from: "2026-09-10T12:00:00Z")!
        func check(_ condition: @autoclosure () -> Bool, _ name: String) {
            precondition(condition(), name)
            assertions += 1
        }
        func rejects(_ json: String, grok: Bool = false) {
            do {
                if grok { _ = try UsageParser.grok(Data(json.utf8), now: now) }
                else { _ = try UsageParser.monthly(Data(json.utf8), now: now) }
                preconditionFailure("Invalid quota was accepted")
            } catch { assertions += 1 }
        }
        checkKeychainInteraction()
        let iso = ISO8601DateFormatter()
        for (start, end, zone, weekdays, days) in [
            ("2026-09-13T12:00:00Z", "2026-09-14T12:00:00Z", "UTC", 1, 2),
            ("2026-11-01T00:00:00-07:00", "2026-11-02T00:00:00-08:00", "America/Los_Angeles", 0, 1),
            ("2026-03-08T00:00:00-08:00", "2026-03-09T00:00:00-07:00", "America/Los_Angeles", 0, 1),
            ("2026-09-11T23:59:00Z", "2026-09-14T00:00:00Z", "UTC", 1, 3),
            ("2026-09-14T01:00:00Z", "2026-09-14T12:00:00Z", "UTC", 1, 1)
        ] {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: zone)!
            let start = iso.date(from: start)!
            let quota = Quota(id: "C", name: "Calendar", used: 50, reset: iso.date(from: end)!, updated: start)
            check(quota.daysLeft(at: start, workdaysOnly: true, calendar: calendar) == weekdays, "Weekday overlap: \(end)")
            check(quota.daysLeft(at: start, calendar: calendar) == days, "Calendar overlap: \(end)")
        }
        for timestamp in ["true", "false", "null", "\"Infinity\"", "\"1e309\"", "32503680000000", "0", "-1"] {
            rejects("{\"billingCycleEnd\":\(timestamp),\"planUsage\":{\"autoPercentUsed\":0,\"apiPercentUsed\":0}}")
        }
        let monthly = try UsageParser.monthly(Data("""
        {"billingCycleEnd":"1791114713000","planUsage":{"autoPercentUsed":12.25,"apiPercentUsed":14}}
        """.utf8), now: now)
        check(monthly.count == 2, "Two monthly pools")
        check(monthly[0].name == "Plan" && monthly[1].name == "Other Models", "Plan pool keeps its id and drops the Cursor name")
        check(monthly[0].remaining == 87.75, "Remaining percentage")
        check(monthly[1].remaining == 86, "Other models independently parsed")
        check(monthly[0].reset.timeIntervalSince1970 == 1791114713, "Milliseconds decoded")
        check(!monthly[0].isStale(at: now), "Fresh response")
        check(monthly[0].isStale(at: now.addingTimeInterval(181)), "Old response is stale")
        let codexJSON = Data("""
        {"id":2,"result":{"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":33,"windowDurationMins":10080,"resetsAt":1790338564},"secondary":null}}}}
        """.utf8)
        let codex = try CodexUsage.parse(codexJSON, at: now)
        check(codex.count == 1 && codex[0].name == "Codex · Weekly" && codex[0].remaining == 67, "Codex weekly limit parsed")
        check(codex[0].reset.timeIntervalSince1970 == 1790338564, "Codex reset is seconds")
        check(codex[0].windowMinutes == 10080, "Codex window duration is kept for pacing")
        let twoWindows = Data("""
        {"id":2,"result":{"rateLimitsByLimitId":{"codex":{"primary":{"usedPercent":20,"windowDurationMins":300,"resetsAt":1790330000},"secondary":{"usedPercent":40,"windowDurationMins":10080,"resetsAt":1790338564}}}}}
        """.utf8)
        let both = try CodexUsage.parse(twoWindows, at: now)
        check(both.count == 2 && both[0].name == "Codex · 5 hours" && both[1].name == "Codex · Weekly", "Codex shows both returned windows")
        check(both[0].windowMinutes == 300 && both[1].windowMinutes == 10080, "Each Codex window keeps its own duration")
        do { _ = try CodexUsage.parse(Data("{\"id\":2,\"result\":{}}".utf8), at: now); preconditionFailure("Missing Codex limit was accepted") }
        catch { assertions += 1 }
        let claudeNow = Date(timeIntervalSince1970: 1_790_000_000)
        let claudeSession = Date(timeIntervalSince1970: 1_790_000_000 + 3 * 3600)
        let claudeWeek = Date(timeIntervalSince1970: 1_790_000_000 + 5 * 86400)
        let claudeISO = ISO8601DateFormatter()
        claudeISO.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let claudeJSON = Data("""
        {"five_hour":{"utilization":25.5,"resets_at":"\(claudeISO.string(from: claudeSession))"},
         "seven_day":{"utilization":10,"resets_at":"\(ISO8601DateFormatter().string(from: claudeWeek))"},
         "seven_day_opus":null,"extra_usage":{"is_enabled":false}}
        """.utf8)
        let claude = try ClaudeUsage.parse(claudeJSON, at: claudeNow)
        check(claude.count == 2 && claude[0].name == "Claude · 5 hours" && claude[1].name == "Claude · Weekly", "Claude shows session then weekly window")
        check(claude[0].remaining == 74.5 && claude[1].remaining == 90, "Claude utilization is a percentage used")
        check(claude[0].windowMinutes == 300 && claude[1].windowMinutes == 10080, "Claude windows keep their durations")
        check(!claude[0].isStale(at: claudeNow.addingTimeInterval(600)) && claude[0].isStale(at: claudeNow.addingTimeInterval(901)),
              "Claude readings stay fresh across the 5-minute poll interval")
        check(monthly[0].isStale(at: now.addingTimeInterval(181)), "Other providers keep the 3-minute stale window")
        check(abs(claude[0].reset.timeIntervalSince(claudeSession)) < 0.001, "Claude fractional-second reset parsed")
        let weeklyOnly = try ClaudeUsage.parse(Data("""
        {"five_hour":null,"seven_day":{"utilization":10,"resets_at":"\(ISO8601DateFormatter().string(from: claudeWeek))"}}
        """.utf8), at: claudeNow)
        check(weeklyOnly.count == 1 && weeklyOnly[0].id == "claude-seven_day", "Inactive Claude window is skipped")
        for bad in [#"{"five_hour":null,"seven_day":null}"#, #"{"five_hour":{"utilization":true,"resets_at":"2026-10-28T17:39:59Z"}}"#,
                    #"{"five_hour":{"utilization":150,"resets_at":"2026-10-28T17:39:59Z"}}"#, #"{"five_hour":{"utilization":5,"resets_at":"2099-01-01T00:00:00Z"}}"#,
                    "[]"] {
            do { _ = try ClaudeUsage.parse(Data(bad.utf8), at: claudeNow); preconditionFailure("Bad Claude response accepted: \(bad)") }
            catch { assertions += 1 }
        }
        func credential(_ json: String) -> ClaudeUsage.Credential { ClaudeUsage.credential(from: Data(json.utf8), at: claudeNow) }
        let expiresLater = Int(claudeNow.timeIntervalSince1970 * 1000) + 3_600_000
        let expiredAlready = Int(claudeNow.timeIntervalSince1970 * 1000) - 1000
        check(credential(#"{"claudeAiOauth":{"accessToken":"t","expiresAt":\#(expiresLater)}}"#) == .token("t"), "Valid Claude Code token accepted")
        check(credential(#"{"claudeAiOauth":{"accessToken":"t","expiresAt":\#(expiredAlready)}}"#) == .expired, "Expired Claude Code token is not sent")
        check(credential(#"{"claudeAiOauth":{"accessToken":"t"}}"#) == .token("t"), "Token without expiry is tried")
        check(credential(#"{"mcpOAuth":{}}"#) == .unusable && credential("not json") == .unusable && credential(#"{"claudeAiOauth":{"accessToken":""}}"#) == .unusable,
              "Credentials without a Claude subscription token are unusable")
        let zero = try UsageParser.monthly(Data("""
        {"billingCycleEnd":1791114713000,"planUsage":{"autoPercentUsed":0,"apiPercentUsed":125}}
        """.utf8))
        check(zero[0].remaining == 100, "Explicit zero is valid")
        check(zero[1].remaining == 0, "Over quota never becomes negative")
        rejects("{}")
        rejects("[]")
        rejects("{\"billingCycleEnd\":1791114713000,\"planUsage\":{\"autoPercentUsed\":0}}")
        rejects("{\"billingCycleEnd\":\"NaN\",\"planUsage\":{\"autoPercentUsed\":0,\"apiPercentUsed\":0}}")
        rejects("{\"billingCycleEnd\":1791114713000,\"planUsage\":{\"autoPercentUsed\":true,\"apiPercentUsed\":0}}")
        rejects("{\"billingCycleEnd\":1791114713000,\"planUsage\":{\"autoPercentUsed\":-1,\"apiPercentUsed\":0}}")
        let grok = try UsageParser.grok(Data("""
        {"usagePercent":2.250393,"nextResetTimestampUtc":"2026-09-16T18:40:25.160Z","hasNonZeroIncludedLimit":true}
        """.utf8), now: now)
        check(abs(grok.remaining - 97.749607) < 0.000001, "Grok percentages are not fractions")
        check(grok.reset != monthly[0].reset, "Grok has its own reset")
        let grokZero = try UsageParser.grok(Data("""
        {"usagePercent":0,"nextResetTimestampUtc":"2026-09-16T18:40:25Z"}
        """.utf8))
        check(grokZero.remaining == 100, "Whole-second Grok timestamp and zero usage")
        rejects("{}", grok: true)
        rejects("{\"usagePercent\":0,\"includedLimitZero\":true,\"nextResetTimestampUtc\":\"2026-09-16T18:40:25Z\"}", grok: true)
        rejects("{\"usagePercent\":0,\"nextResetTimestampUtc\":\"bad date\"}", grok: true)
        let example = Quota(id: "C", name: "Example", used: 20, reset: now.addingTimeInterval(20 * 86400), updated: now)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        check(example.safePerDay(at: now, calendar: calendar) == 80.0 / 21, "Noon-to-noon across 20 elapsed days overlaps 21 dates")
        let midnight = calendar.startOfDay(for: now)
        let fullDays = Quota(id: "C", name: "Full days", used: 20, reset: midnight.addingTimeInterval(20 * 86400), updated: midnight)
        check(fullDays.safePerDay(at: midnight, calendar: calendar) == 4, "80% left / 20 whole calendar days = 4 percentage points per day")
        check(example.safePerDay(at: example.reset) == nil, "No pacing after reset")
        check(example.isStale(at: example.reset), "Reset invalidates old data")
        let saturday = ISO8601DateFormatter().date(from: "2026-09-12T12:00:00Z")!
        let weekend = Quota(id: "G", name: "Weekend", used: 50, reset: saturday.addingTimeInterval(86400), updated: saturday)
        check(weekend.safePerDay(at: saturday, workdaysOnly: true, calendar: calendar) == nil, "Zero weekdays is unavailable, not an invented allowance")
        let week = Quota(id: "G", name: "Week", used: 50, reset: now.addingTimeInterval(7 * 86400), updated: now)
        check(week.daysLeft(at: now, workdaysOnly: true, calendar: calendar) == 6, "Noon-to-noon week includes both partial Thursdays")
        check(week.safePerDay(at: now, workdaysOnly: true, calendar: calendar) == 50.0 / 6, "Partial-weekday pacing")
        let fullWeek = Quota(id: "C", name: "Full week", used: 50, reset: midnight.addingTimeInterval(7 * 86400), updated: midnight)
        check(fullWeek.daysLeft(at: midnight, workdaysOnly: true, calendar: calendar) == 5, "Five weekdays in a midnight-to-midnight week")
        // Far-future resets are rejected as malformed instead of producing tiny allowances.
        let farMonthlyMs = Int64((now.timeIntervalSince1970 + 400 * 86400) * 1000)
        rejects("{\"billingCycleEnd\":\(farMonthlyMs),\"planUsage\":{\"autoPercentUsed\":10,\"apiPercentUsed\":10}}")
        let farGrokDate = ISO8601DateFormatter().string(from: now.addingTimeInterval(100 * 86400))
        rejects("{\"usagePercent\":10,\"nextResetTimestampUtc\":\"\(farGrokDate)\"}", grok: true)
        // O(1) long-range pacing: 400-day window completes without looping to reset.
        let longReset = now.addingTimeInterval(400 * 86400)
        let longQuota = Quota(id: "C", name: "Long", used: 50, reset: longReset, updated: now)
        let longDays = longQuota.daysLeft(at: now, calendar: calendar)
        check(longDays > 390 && longDays <= 402, "Long-range calendar count is bounded and sane")
        let longWeekdays = longQuota.daysLeft(at: now, workdaysOnly: true, calendar: calendar)
        check(longWeekdays > 0 && longWeekdays < longDays, "Long-range weekday count is a proper subset")
        // Token cleaning: trim whitespace and unwrap JSON-quoted storage values.
        check((try? Authentication.cleanToken("  abc123  ")) == "abc123", "Token whitespace is trimmed")
        check((try? Authentication.cleanToken("\"abc123\"")) == "abc123", "JSON-quoted token is unwrapped")
        do { _ = try Authentication.cleanToken("   "); preconditionFailure("Blank token was accepted") } catch { assertions += 1 }
        do { _ = try Authentication.cleanToken("\"\""); preconditionFailure("Empty quoted token was accepted") } catch { assertions += 1 }
        // Remaining time formatting: sub-24-hour durations and multi-day pluralization
        let sameDayQuota = Quota(id: "G", name: "Grok", used: 63.1, reset: now.addingTimeInterval(4 * 3600 + 33 * 60 + 15), updated: now)
        check(sameDayQuota.resetRemainingText(at: now, calendar: calendar) == "4 hours and 34 minutes left", "Same-day hours and minutes")
        check(sameDayQuota.resetRemainingText(at: now, workdaysOnly: true, calendar: calendar) == "4 hours and 34 minutes left", "Same-day respects hour format with workdaysOnly")

        let exactHourQuota = Quota(id: "G", name: "Grok", used: 10, reset: now.addingTimeInterval(2 * 3600), updated: now)
        check(exactHourQuota.resetRemainingText(at: now, calendar: calendar) == "2 hours left", "Exact hours plural")

        let oneHourQuota = Quota(id: "G", name: "Grok", used: 10, reset: now.addingTimeInterval(3600), updated: now)
        check(oneHourQuota.resetRemainingText(at: now, calendar: calendar) == "1 hour left", "Exact 1 hour singular")

        let oneHourOneMinQuota = Quota(id: "G", name: "Grok", used: 10, reset: now.addingTimeInterval(3660), updated: now)
        check(oneHourOneMinQuota.resetRemainingText(at: now, calendar: calendar) == "1 hour and 1 minute left", "1 hour and 1 minute singulars")

        let minutesQuota = Quota(id: "G", name: "Grok", used: 10, reset: now.addingTimeInterval(34 * 60), updated: now)
        check(minutesQuota.resetRemainingText(at: now, calendar: calendar) == "34 minutes left", "Minutes only plural")

        let oneMinQuota = Quota(id: "G", name: "Grok", used: 10, reset: now.addingTimeInterval(60), updated: now)
        check(oneMinQuota.resetRemainingText(at: now, calendar: calendar) == "1 minute left", "1 minute singular")

        let subMinuteQuota = Quota(id: "G", name: "Grok", used: 10, reset: now.addingTimeInterval(15), updated: now)
        check(subMinuteQuota.resetRemainingText(at: now, calendar: calendar) == "< 1 minute left", "Under one minute left")

        let pastQuota = Quota(id: "G", name: "Grok", used: 10, reset: now.addingTimeInterval(-10), updated: now)
        check(pastQuota.resetRemainingText(at: now, calendar: calendar) == "0 days left", "Past reset returns 0 days left")
        check(pastQuota.resetRemainingText(at: now, workdaysOnly: true, calendar: calendar) == "0 days left", "Expired countdown is independent of weekday pacing")

        let tomorrowMidnight = midnight.addingTimeInterval(86400)
        let oneDayQuota = Quota(id: "C", name: "Cursor", used: 10, reset: tomorrowMidnight, updated: now)
        check(oneDayQuota.resetRemainingText(at: now, calendar: calendar) == "12 hours left", "Midnight reset uses elapsed hours")

        let tomorrowQuota = Quota(id: "C", name: "Cursor", used: 10, reset: now.addingTimeInterval(23 * 3600 + 30 * 60), updated: now)
        check(tomorrowQuota.daysLeft(at: now, calendar: calendar) == 2, "Pacing still counts both overlapping dates")
        check(tomorrowQuota.resetRemainingText(at: now, calendar: calendar) == "23 hours and 30 minutes left", "Tomorrow under 24 hours uses hours and minutes")
        check(tomorrowQuota.resetRemainingText(at: now, workdaysOnly: true, calendar: calendar) == "23 hours and 30 minutes left", "Weekday pacing does not affect sub-day countdown")

        let almostDayQuota = Quota(id: "C", name: "Cursor", used: 10, reset: now.addingTimeInterval(86400 - 1), updated: now)
        check(almostDayQuota.resetRemainingText(at: now, calendar: calendar) == "24 hours left", "Sub-day duration rounds up to the nearest minute")
        check(oneDayQuota.resetRemainingText(at: midnight, calendar: calendar) == "1 day left", "Exactly 24 hours retains day format")
        check(fullDays.resetRemainingText(at: midnight, calendar: calendar) == "20 days left", "Multi-day plural")
        check(fullWeek.resetRemainingText(at: midnight, workdaysOnly: true, calendar: calendar) == "7 days left", "Countdown includes weekends even with weekday pacing")

        let weeklyQuota = Quota(id: "W", name: "Weekly", used: 18, reset: now.addingTimeInterval(7 * 86400), updated: now)
        check(weeklyQuota.daysLeft(at: now, calendar: calendar) == 8, "Weekly pacing includes partial dates at both ends")
        check(weeklyQuota.resetRemainingText(at: now, calendar: calendar) == "7 days left", "Seven-day countdown must not show eight days")
        let nearlyWeeklyQuota = Quota(id: "W", name: "Weekly", used: 18, reset: now.addingTimeInterval(6 * 86400 + 23 * 3600), updated: now)
        check(nearlyWeeklyQuota.resetRemainingText(at: now, calendar: calendar) == "6 days and 23 hours left", "Partial days show elapsed days and hours")
        let dayAndHourQuota = Quota(id: "W", name: "Weekly", used: 18, reset: now.addingTimeInterval(25 * 3600), updated: now)
        check(dayAndHourQuota.resetRemainingText(at: now, calendar: calendar) == "1 day and 1 hour left", "Day and hour singulars")

        // Fixed morning budget: stable all day, redistributes tomorrow.
        // Spec example: 2.1% used / 3.5% budget leaves 1.4% available;
        // 0.7% over budget is explicit and red.
        let morning = calendar.date(from: DateComponents(year: 2026, month: 9, day: 17, hour: 8))!
        let afternoon = calendar.date(from: DateComponents(year: 2026, month: 9, day: 17, hour: 18))!
        let nextMorning = calendar.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 8))!
        let morningStart = calendar.startOfDay(for: morning)
        let budgetReset = morningStart.addingTimeInterval(20 * 86400)
        func close(_ a: Double?, _ b: Double, _ name: String) {
            guard let a, abs(a - b) < 0.000001 else { preconditionFailure("\(name): \(String(describing: a)) != \(b)") }
            assertions += 1
        }
        check(DailyPacing.dayKey(for: morning, calendar: calendar) == "2026-09-17", "Day key is local yyyy-MM-dd")
        check(DailyPacing.dayKey(for: nextMorning, calendar: calendar) == "2026-09-18", "Day key rolls at midnight")
        let morningQuota = Quota(id: "C", name: "Cursor", used: 30, reset: budgetReset, updated: morning)
        var anchor = DailyPacing.nextAnchor(for: morningQuota, now: morning, existing: nil, calendar: calendar)
        check(anchor.day == "2026-09-17" && anchor.startUsed == 30 && anchor.startRemaining == 70, "First snapshot freezes morning baseline")
        check(anchor.lastUsed == 30 && anchor.lastDay == "2026-09-17", "First snapshot tracks last observation")
        let morningInfo = morningQuota.dailyInfo(at: morning, anchor: anchor, calendar: calendar)
        close(morningInfo.budget, 3.5, "Morning budget is remaining/days")
        check(morningInfo.usedToday == 0, "Morning spend starts at zero")
        close(morningInfo.available, 3.5, "Morning availability equals budget")
        check(!morningInfo.isOver && !morningInfo.isWarning, "Fresh morning is on pace")
        // Afternoon: same baseline, budget steady, spend grows.
        let afternoonQuota = Quota(id: "C", name: "Cursor", used: 32.1, reset: budgetReset, updated: afternoon)
        let sameDay = DailyPacing.nextAnchor(for: afternoonQuota, now: afternoon, existing: anchor, calendar: calendar)
        check(sameDay.day == "2026-09-17" && sameDay.startUsed == 30 && sameDay.startRemaining == 70, "Intraday refresh keeps morning baseline")
        check(sameDay.lastUsed == 32.1, "Intraday refresh tracks last usage")
        let dayInfo = afternoonQuota.dailyInfo(at: afternoon, anchor: sameDay, calendar: calendar)
        close(dayInfo.budget, 3.5, "Budget holds steady while spending")
        check(abs(dayInfo.usedToday - 2.1) < 0.000001, "Today's spend is delta from morning")
        close(dayInfo.available, 1.4, "Available is budget minus spend")
        check(dayInfo.overBy == nil && !dayInfo.isOver, "Under budget is not over")
        close(dayInfo.fraction, 0.6, "Progress is spend/budget")
        // Warning at 80% and over-budget state.
        let warnQuota = Quota(id: "C", name: "Cursor", used: 32.8, reset: budgetReset, updated: afternoon)
        let warnInfo = warnQuota.dailyInfo(at: afternoon, anchor: sameDay, calendar: calendar)
        check(warnInfo.isWarning && !warnInfo.isOver, "80% of budget turns amber")
        let okQuota = Quota(id: "C", name: "Cursor", used: 32.79, reset: budgetReset, updated: afternoon)
        check(!okQuota.dailyInfo(at: afternoon, anchor: sameDay, calendar: calendar).isWarning, "Below 80% stays neutral")
        let overQuota = Quota(id: "C", name: "Cursor", used: 34.2, reset: budgetReset, updated: afternoon)
        let overInfo = overQuota.dailyInfo(at: afternoon, anchor: sameDay, calendar: calendar)
        close(overInfo.overBy, 0.7, "Overage is explicit")
        check(overInfo.isOver && !overInfo.isWarning, "Over budget is red, not amber")
        check((overInfo.fraction ?? 0) > 1, "Over-budget fraction exceeds one")
        // Next morning: overnight spend carries, savings/overspend redistribute.
        anchor = sameDay
        let carryQuota = Quota(id: "C", name: "Cursor", used: 33.0, reset: budgetReset, updated: nextMorning)
        let nextAnchor = DailyPacing.nextAnchor(for: carryQuota, now: nextMorning, existing: anchor, calendar: calendar)
        check(nextAnchor.day == "2026-09-18" && abs(nextAnchor.startUsed - 32.1) < 0.000001, "Overnight baseline carries last observation")
        check(abs(nextAnchor.startRemaining - 67.9) < 0.000001, "Morning balance is pre-spend quota")
        let nextInfo = carryQuota.dailyInfo(at: nextMorning, anchor: nextAnchor, calendar: calendar)
        check(abs(nextInfo.usedToday - 0.9) < 0.000001, "Overnight spend counts toward today")
        close(nextInfo.budget, 67.9 / 19.0, "Tomorrow redistributes from fresh remaining")
        // New billing cycle resets the baseline even on the same calendar day.
        let newCycle = Quota(id: "C", name: "Cursor", used: 1, reset: budgetReset.addingTimeInterval(30 * 86400), updated: afternoon)
        let cycleAnchor = DailyPacing.nextAnchor(for: newCycle, now: afternoon, existing: sameDay, calendar: calendar)
        check(cycleAnchor.startUsed == 1 && cycleAnchor.startRemaining == 99, "New cycle starts fresh")
        check(newCycle.dailyInfo(at: afternoon, anchor: cycleAnchor, calendar: calendar).usedToday == 0, "New cycle spend starts at zero")
        // Downward server corrections never show negative spend.
        let dipQuota = Quota(id: "C", name: "Cursor", used: 29, reset: budgetReset, updated: afternoon)
        let dipAnchor = DailyPacing.nextAnchor(for: dipQuota, now: afternoon, existing: sameDay, calendar: calendar)
        check(dipQuota.dailyInfo(at: afternoon, anchor: dipAnchor, calendar: calendar).usedToday == 0, "Intraday correction clamps to zero")
        let gapAnchor = DailyAnchor(day: "2026-09-17", startUsed: 30, startRemaining: 70, reset: budgetReset, lastUsed: 40, lastDay: "2026-09-17")
        let gapQuota = Quota(id: "C", name: "Cursor", used: 35, reset: budgetReset, updated: nextMorning)
        let gapNext = DailyPacing.nextAnchor(for: gapQuota, now: nextMorning, existing: gapAnchor, calendar: calendar)
        check(gapQuota.dailyInfo(at: nextMorning, anchor: gapNext, calendar: calendar).usedToday == 0, "New-day correction clamps to zero")
        // No weekdays left has no budget (not an invented allowance).
        check(weekend.dailyInfo(at: saturday, anchor: DailyPacing.nextAnchor(for: weekend, now: saturday, existing: nil, calendar: calendar), workdaysOnly: true, calendar: calendar).budget == nil, "Weekend budget is unavailable")
        // Zero-balance edge: empty budget with spend is over; without spend is idle.
        let emptyInfo = DailyBudgetInfo(budget: 0, usedToday: 0)
        check(emptyInfo.fraction == 0 && !emptyInfo.isOver && !emptyInfo.isWarning, "Empty budget without spend is idle")
        let emptyOver = DailyBudgetInfo(budget: 0, usedToday: 1)
        check(emptyOver.isOver && emptyOver.fraction == 1, "Any spend against an empty budget is over")
        // Missing anchor falls back to a live estimate with zero spend today.
        let fallback = morningQuota.dailyInfo(at: morning, anchor: nil, calendar: calendar)
        close(fallback.budget, morningQuota.safePerDay(at: morning, calendar: calendar) ?? -1, "Missing anchor falls back to live pacing")
        check(fallback.usedToday == 0, "Missing anchor shows no spend yet")
        // Anchors survive a UserDefaults round-trip (restart persistence).
        let encoded = try JSONEncoder().encode(nextAnchor)
        let decoded = try JSONDecoder().decode(DailyAnchor.self, from: encoded)
        check(decoded == nextAnchor, "Daily anchor is Codable for persistence")
        // Short Codex windows pace by duration, not reset date: the budget is
        // the full window remaining and spend grows against it instead of
        // shrinking the budget.
        let windowStart = calendar.date(from: DateComponents(year: 2026, month: 9, day: 17, hour: 10))!
        let windowLater = calendar.date(from: DateComponents(year: 2026, month: 9, day: 17, hour: 13))!
        let windowReset = windowStart.addingTimeInterval(5 * 3600)
        let shortMorning = Quota(id: "codex-primary", name: "Codex · 5 hours", used: 20, reset: windowReset, updated: windowStart, windowMinutes: 300)
        let shortAnchor = DailyPacing.nextAnchor(for: shortMorning, now: windowStart, existing: nil, calendar: calendar)
        let shortInfo = shortMorning.dailyInfo(at: windowStart, anchor: shortAnchor, calendar: calendar)
        close(shortInfo.budget, 80, "Short-window budget is the full window remaining")
        check(shortInfo.usedToday == 0, "Short-window spend starts at zero")
        let shortAfternoon = Quota(id: "codex-primary", name: "Codex · 5 hours", used: 23.5, reset: windowReset, updated: windowLater, windowMinutes: 300)
        let shortSame = DailyPacing.nextAnchor(for: shortAfternoon, now: windowLater, existing: shortAnchor, calendar: calendar)
        let shortLaterInfo = shortAfternoon.dailyInfo(at: windowLater, anchor: shortSame, calendar: calendar)
        close(shortLaterInfo.budget, 80, "Short-window budget holds steady intraday")
        check(abs(shortLaterInfo.usedToday - 3.5) < 0.000001, "Short-window spend grows against the fixed budget")
        // A fresh window (changed reset) starts a new baseline even the same day.
        let nextWindowReset = windowReset.addingTimeInterval(5 * 3600)
        let nextWindow = Quota(id: "codex-primary", name: "Codex · 5 hours", used: 2, reset: nextWindowReset, updated: windowLater, windowMinutes: 300)
        let nextWindowAnchor = DailyPacing.nextAnchor(for: nextWindow, now: windowLater, existing: shortSame, calendar: calendar)
        check(nextWindow.dailyInfo(at: windowLater, anchor: nextWindowAnchor, calendar: calendar).usedToday == 0, "New window starts a fresh baseline")
        // A 22:00–03:00 window touches two calendar dates but still paces
        // against the full allowance — date-counting would halve it to 40.
        let lateStart = calendar.date(from: DateComponents(year: 2026, month: 9, day: 17, hour: 23))!
        let lateReset = calendar.date(from: DateComponents(year: 2026, month: 9, day: 18, hour: 3))!
        let lateQuota = Quota(id: "codex-primary", name: "Codex · 5 hours", used: 20, reset: lateReset, updated: lateStart, windowMinutes: 300)
        check(lateQuota.daysLeft(at: lateStart, calendar: calendar) == 2, "Date-counting still sees two dates")
        let lateAnchor = DailyPacing.nextAnchor(for: lateQuota, now: lateStart, existing: nil, calendar: calendar)
        close(lateQuota.dailyInfo(at: lateStart, anchor: lateAnchor, calendar: calendar).budget, 80, "Midnight-crossing windows keep the full budget")
        // A Saturday-to-Sunday window with weekday-only pacing still has a
        // budget: duration pacing ignores the toggle for sub-day windows.
        let satNight = calendar.date(from: DateComponents(year: 2026, month: 9, day: 19, hour: 22))!
        let sunMorning = calendar.date(from: DateComponents(year: 2026, month: 9, day: 20, hour: 2))!
        let weekendWindow = Quota(id: "codex-primary", name: "Codex · 5 hours", used: 20, reset: sunMorning, updated: satNight, windowMinutes: 300)
        let weekendAnchor = DailyPacing.nextAnchor(for: weekendWindow, now: satNight, existing: nil, calendar: calendar)
        close(weekendWindow.dailyInfo(at: satNight, anchor: weekendAnchor, workdaysOnly: true, calendar: calendar).budget, 80, "Weekend short windows keep a budget with weekday pacing")
        // Rolling windows drift their reset a little every fetch: the baseline
        // must survive that drift, or the budget tracks the live remaining
        // (12 → 11.8) instead of staying fixed while usage grows.
        let rollQ0 = Quota(id: "codex-primary", name: "Codex · 5 hours", used: 20, reset: windowReset, updated: windowStart, windowMinutes: 300)
        let rollA0 = DailyPacing.nextAnchor(for: rollQ0, now: windowStart, existing: nil, calendar: calendar)
        let rollQ1 = Quota(id: "codex-primary", name: "Codex · 5 hours", used: 21.5, reset: windowReset.addingTimeInterval(60), updated: windowLater, windowMinutes: 300)
        let rollA1 = DailyPacing.nextAnchor(for: rollQ1, now: windowLater, existing: rollA0, calendar: calendar)
        check(rollA1.startUsed == 20 && rollA1.startRemaining == 80, "Reset drift keeps the morning baseline")
        check(rollA1.reset == windowReset.addingTimeInterval(60), "Drifted reset is tracked so drift never accumulates")
        close(rollQ1.dailyInfo(at: windowLater, anchor: rollA1, calendar: calendar).budget, 80, "Budget stays fixed while a rolling window drifts")
        check(abs(rollQ1.dailyInfo(at: windowLater, anchor: rollA1, calendar: calendar).usedToday - 1.5) < 0.000001, "Usage grows against the fixed budget during drift")
        let rollQ2 = Quota(id: "codex-primary", name: "Codex · 5 hours", used: 23.5, reset: windowReset.addingTimeInterval(120), updated: windowLater, windowMinutes: 300)
        let rollA2 = DailyPacing.nextAnchor(for: rollQ2, now: windowLater, existing: rollA1, calendar: calendar)
        close(rollQ2.dailyInfo(at: windowLater, anchor: rollA2, calendar: calendar).budget, 80, "Budget still fixed after continued drift")
        // A jump of half a window length or more is a genuinely new window.
        let jumped = Quota(id: "codex-primary", name: "Codex · 5 hours", used: 2, reset: windowReset.addingTimeInterval(9000), updated: windowLater, windowMinutes: 300)
        let jumpedAnchor = DailyPacing.nextAnchor(for: jumped, now: windowLater, existing: rollA2, calendar: calendar)
        check(jumped.dailyInfo(at: windowLater, anchor: jumpedAnchor, calendar: calendar).usedToday == 0, "Full-window reset jump starts a fresh baseline")
        // Intraday dips (old usage falling out of a rolling window) don't
        // rewind the baseline; the display clamps at zero instead.
        let dipRolling = Quota(id: "codex-primary", name: "Codex · 5 hours", used: 18, reset: windowReset.addingTimeInterval(180), updated: windowLater, windowMinutes: 300)
        let rollDipAnchor = DailyPacing.nextAnchor(for: dipRolling, now: windowLater, existing: rollA2, calendar: calendar)
        check(rollDipAnchor.startUsed == 20, "Rolling dips keep the morning baseline")
        check(dipRolling.dailyInfo(at: windowLater, anchor: rollDipAnchor, calendar: calendar).usedToday == 0, "Dips below baseline show zero, not negative")
        // A weekly reset that lands just under half a window later (~3.48d
        // < 3.5d) is a new cycle, not drift. Regression: Sep 2026 Codex
        // reset Sep 30 → Oct 3 with usage 38% → 2% was mistaken for drift,
        // pinning today's spend at zero for the rest of the cycle.
        let cycleDay = calendar.date(from: DateComponents(year: 2026, month: 9, day: 26, hour: 12))!
        let resetSep30 = calendar.date(from: DateComponents(year: 2026, month: 9, day: 30, hour: 7, minute: 8))!
        let resetOct3 = resetSep30.addingTimeInterval(300553)
        let preReset = Quota(id: "codex-primary", name: "Codex · Weekly", used: 38, reset: resetSep30, updated: cycleDay, windowMinutes: 10080)
        let preAnchor = DailyPacing.nextAnchor(for: preReset, now: cycleDay, existing: nil, calendar: calendar)
        let postReset = Quota(id: "codex-primary", name: "Codex · Weekly", used: 2, reset: resetOct3, updated: cycleDay, windowMinutes: 10080)
        let postAnchor = DailyPacing.nextAnchor(for: postReset, now: cycleDay, existing: preAnchor, calendar: calendar)
        check(postAnchor.startUsed == 2 && postAnchor.startRemaining == 98, "Weekly reset starts a fresh baseline")
        check(postReset.dailyInfo(at: cycleDay, anchor: postAnchor, calendar: calendar).usedToday == 0, "Fresh cycle spend starts at zero")
        // Repair path: an anchor whose reset already drifted onto the new
        // cycle before the fix (startUsed 38 vs used 2, same day) still
        // starts fresh via the plunge rule instead of clamping at zero.
        let dayKey = DailyPacing.dayKey(for: cycleDay, calendar: calendar)
        let drifted = DailyAnchor(day: dayKey, startUsed: 38, startRemaining: 62, reset: resetOct3, lastUsed: 2, lastDay: dayKey)
        let repaired = DailyPacing.nextAnchor(for: postReset, now: cycleDay, existing: drifted, calendar: calendar)
        check(repaired.startUsed == 2 && repaired.startRemaining == 98, "Same-day plunge repairs a stale baseline")
        check(postReset.dailyInfo(at: cycleDay, anchor: repaired, calendar: calendar).usedToday == 0, "Repaired baseline shows zero spend, not negative")
        // Non-windowed pools keep the exact reset check: any shift is a new cycle.
        let exactA = DailyPacing.nextAnchor(for: morningQuota, now: morning, existing: nil, calendar: calendar)
        let shiftedCycle = Quota(id: "C", name: "Cursor", used: 31, reset: budgetReset.addingTimeInterval(30), updated: afternoon)
        let shiftedAnchor = DailyPacing.nextAnchor(for: shiftedCycle, now: afternoon, existing: exactA, calendar: calendar)
        check(shiftedAnchor.startUsed == 31, "Cursor reset shifts still start a fresh baseline")

        try await checkSessionRefresh()
        try checkClaudeRefresh()
        try checkSQLiteFixture()
        try checkSealedSession()
        print("Passed \(assertions) parser and pacing checks.")
        if CommandLine.arguments.contains("--live") {
            let token = try await Authentication.automaticToken(allowPrompt: true)
            let liveMonthly = try UsageParser.monthly(await CursorAPI.fetch("GetCurrentPeriodUsage", token: token))
            let liveGrok = try UsageParser.grok(await CursorAPI.fetch("GetSandUsageStatus", token: token))
            for quota in liveMonthly + [liveGrok] {
                print(String(format: "%@: %.2f%% left; %.2f%% safe per day", quota.name, quota.remaining, quota.safePerDay() ?? 0))
            }
            print("Live Swift API checks passed. No credentials printed or persisted.")
        }
        if CommandLine.arguments.contains("--live-codex") {
            let limits = try await CodexUsage.fetch()
            for limit in limits {
                print(String(format: "%@: %.1f%% left", limit.name, limit.remaining))
            }
            print("Live Codex app-server check passed. No credentials printed or persisted.")
        }
    }

    /// Observe the actual process-wide Security setting without reading,
    /// creating, unlocking, or modifying any of the user's Keychain items.
    static func checkKeychainInteraction() {
        func interactionAllowed() -> Bool {
            var allowed = DarwinBoolean(false)
            precondition(SecKeychainGetUserInteractionAllowed(&allowed) == errSecSuccess)
            return allowed.boolValue
        }
        let original = interactionAllowed()
        let status = KeychainReader.withInteraction(allowed: false) { context in
            precondition(context.interactionNotAllowed, "Data-protection Keychain UI is disabled")
            precondition(!interactionAllowed(), "Legacy login Keychain UI is disabled")
            let nested = KeychainReader.withInteraction(allowed: true) { context in
                precondition(!context.interactionNotAllowed && interactionAllowed(), "An explicit retry permits UI")
                return errSecUserCanceled
            }
            precondition(nested == errSecUserCanceled && !interactionAllowed(), "Cancellation restores the outer policy")
            return errSecInteractionNotAllowed
        }
        precondition(status == errSecInteractionNotAllowed, "The protected read's error is preserved")
        precondition(interactionAllowed() == original, "Failed reads restore the original process policy")
        print("Passed Keychain interaction policy checks without accessing credentials.")
    }

    /// Temporary SQLite fixture: verifies readToken against a real database file
    /// without touching the user's Cursor install.
    static func checkSQLiteFixture() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("cadence-test-\(UUID().uuidString).vscdb").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        var db: OpaquePointer?
        precondition(sqlite3_open(path, &db) == SQLITE_OK, "Fixture database opens")
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, "CREATE TABLE ItemTable(key TEXT PRIMARY KEY, value TEXT)", nil, nil, nil) == SQLITE_OK, "Fixture table creates")
        precondition(sqlite3_exec(db, "INSERT INTO ItemTable(key, value) VALUES('cursorAuth/accessToken', '\"fixture-token-123\"')", nil, nil, nil) == SQLITE_OK, "Fixture token inserts")
        let token = try Authentication.readSession(at: path)
        precondition(token.access == "fixture-token-123" && token.refresh == nil, "JSON-quoted fixture token is unwrapped")
        do {
            _ = try Authentication.readToken(at: path + ".missing")
            preconditionFailure("Missing database was accepted")
        } catch { }
    }

    /// Chromium v10 vector: PBKDF2-HMAC-SHA1("test-password", "saltysalt", 1003)
    /// then AES-128-CBC with a 16-space IV. Must not touch the login keychain.
    static func checkSealedSession() throws {
        let sealed = "cursor-safe-storage:v1:djEw77xs6FstqXHTkNQZV4NHBc2Jh0XFiSL1NgQhHYbcTfs="
        let password = Data("test-password".utf8)
        let opened = try CursorSessionSeal.decrypt(sealed, password: password)
        precondition(opened == "fixture-token-123", "Sealed session decrypts")
        do {
            _ = try CursorSessionSeal.decrypt(sealed, password: Data("google-password".utf8))
            preconditionFailure("Wrong keychain password was accepted")
        } catch { }
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("cadence-sealed-\(UUID().uuidString).vscdb").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        var db: OpaquePointer?
        precondition(sqlite3_open(path, &db) == SQLITE_OK, "Sealed fixture database opens")
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, "CREATE TABLE ItemTable(key TEXT PRIMARY KEY, value TEXT)", nil, nil, nil) == SQLITE_OK, "Sealed fixture table creates")
        let sql = "INSERT INTO ItemTable(key, value) VALUES('cursorAuth/accessToken', '\(sealed)')"
        precondition(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "Sealed fixture token inserts")
        let unwrapped = try Authentication.readSession(at: path, password: password)
        precondition(unwrapped.access == "fixture-token-123" && unwrapped.refresh == nil, "Sealed database token is unwrapped")
        do {
            _ = try Authentication.readToken(at: path, password: Data("google-password".utf8))
            preconditionFailure("Sealed database accepted the wrong password")
        } catch { }
    }

    /// Access tokens expire while Grok Build is quit. Cadence renews them from
    /// the stored refresh token and does not call the network in these checks.
    static func checkSessionRefresh() async throws {
        func jwt(exp: Int) -> String {
            func part(_ object: [String: Any]) -> String {
                let data = try! JSONSerialization.data(withJSONObject: object)
                return data.base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "=", with: "")
            }
            return [part(["alg": "none"]), part(["exp": exp]), "sig"].joined(separator: ".")
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fresh = jwt(exp: Int(now.timeIntervalSince1970) + 3600)
        let expiring = jwt(exp: Int(now.timeIntervalSince1970) + 60)
        let expired = jwt(exp: Int(now.timeIntervalSince1970) - 10)
        precondition(CursorAccess.expiry(of: fresh) == Date(timeIntervalSince1970: Double(Int(now.timeIntervalSince1970) + 3600)), "JWT expiry is read from the payload")
        precondition(CursorAccess.isUsable(fresh, now: now) && !CursorAccess.isUsable(expiring, now: now), "Tokens inside five minutes are renewed")
        precondition(CursorAccess.isUsable("not-a-jwt", now: now), "Opaque tokens are tried before a refresh")

        let body = try JSONSerialization.jsonObject(with: CursorAccess.refreshBody(refreshToken: "refresh-fixture")) as? [String: String]
        precondition(body?["grant_type"] == "refresh_token" && body?["client_id"] == CursorAccess.clientID && body?["refresh_token"] == "refresh-fixture",
                     "Refresh request is the desktop client's public call")
        let renewed = try CursorAccess.refreshedAccessToken(from: Data(#"{"access_token":"next","shouldLogout":false}"#.utf8), status: 200)
        precondition(renewed == "next", "Refresh response yields the new access token")
        for rejected in [#"{"shouldLogout":true,"access_token":"ignore"}"#, #"{"access_token":""}"#, "not-json"] {
            do { _ = try CursorAccess.refreshedAccessToken(from: Data(rejected.utf8), status: rejected == "not-json" ? 500 : 200); preconditionFailure("Bad refresh response accepted") }
            catch { }
        }
        do { _ = try CursorAccess.refreshedAccessToken(from: Data(#"{"error":"invalid_grant"}"#.utf8), status: 401); preconditionFailure("Rejected refresh was accepted") }
        catch let error as UsageError {
            precondition(error.localizedDescription == CursorAccess.signInExpired, "A rejected refresh asks for a Grok Build sign-in")
        }

        final class Calls: @unchecked Sendable { var value = 0 }
        let calls = Calls()
        let cache = SessionAccessCache()
        let refresh: @Sendable (String) async throws -> String = { token in
            calls.value += 1
            precondition(token == "refresh-fixture", "The stored refresh token is what gets renewed")
            return "renewed-token"
        }
        let kept = try await CursorAccess.resolve(StoredSession(access: fresh, refresh: "refresh-fixture"), now: now, cache: cache, refresh: refresh)
        precondition(kept == fresh && calls.value == 0, "A fresh access token is used without refreshing")
        let first = try await CursorAccess.resolve(StoredSession(access: expired, refresh: "refresh-fixture"), now: now, cache: cache, refresh: refresh)
        let second = try await CursorAccess.resolve(StoredSession(access: expired, refresh: "refresh-fixture"), now: now, cache: cache, refresh: refresh)
        precondition(first == "renewed-token" && second == "renewed-token" && calls.value == 1, "One refresh serves later checks while Grok Build is quit")
        let forced = try await CursorAccess.resolve(StoredSession(access: fresh, refresh: "refresh-fixture"), forceRefresh: true, now: now, cache: cache, refresh: refresh)
        precondition(forced == "renewed-token" && calls.value == 2, "A rejected sign-in refreshes even when the access token looks current")
        let blocked = Calls()
        do {
            _ = try await CursorAccess.resolve(StoredSession(access: expired, refresh: "session_rt_device"), now: now, cache: SessionAccessCache(), refresh: { _ in
                blocked.value += 1
                return "should-not-run"
            })
            preconditionFailure("Device-bound sign-in was refreshed without its key")
        } catch {
            precondition(blocked.value == 0, "Device-bound sign-in is not sent to the refresh endpoint")
        }
        do {
            _ = try await CursorAccess.resolve(StoredSession(access: expired, refresh: nil), now: now, cache: SessionAccessCache(), refresh: { _ in "nope" })
            preconditionFailure("Expired sign-in without a refresh token was accepted")
        } catch { }

        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("cadence-refresh-\(UUID().uuidString).vscdb").path
        defer { try? FileManager.default.removeItem(atPath: path) }
        var db: OpaquePointer?
        precondition(sqlite3_open(path, &db) == SQLITE_OK, "Refresh fixture database opens")
        defer { sqlite3_close(db) }
        precondition(sqlite3_exec(db, "CREATE TABLE ItemTable(key TEXT PRIMARY KEY, value TEXT)", nil, nil, nil) == SQLITE_OK, "Refresh fixture table creates")
        precondition(sqlite3_exec(db, "INSERT INTO ItemTable(key, value) VALUES('cursorAuth/accessToken', '\"access-fixture\"'), ('cursorAuth/refreshToken', '\"refresh-fixture\"')", nil, nil, nil) == SQLITE_OK, "Refresh fixture rows insert")
        let stored = try Authentication.readSession(at: path)
        precondition(stored.access == "access-fixture" && stored.refresh == "refresh-fixture", "Both saved tokens are read, and neither is written back")
    }

    /// Claude Code rotates its refresh token. Cadence must build that request,
    /// keep every other credential field, and refuse to overwrite a sign-in
    /// Claude Code already replaced. These checks use fixture files only.
    static func checkClaudeRefresh() throws {
        func credentials(access: String, refresh: String?, expiresAt: Double, scopes: [String] = ["user:inference", "user:profile"]) -> Data {
            var oauth: [String: Any] = [
                "accessToken": access,
                "expiresAt": expiresAt,
                "subscriptionType": "max",
                "scopes": scopes,
            ]
            if let refresh { oauth["refreshToken"] = refresh }
            return try! JSONSerialization.data(withJSONObject: ["claudeAiOauth": oauth, "mcpOAuth": ["kept": true]])
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let fresh = credentials(access: "live", refresh: "refresh-fixture", expiresAt: (now.timeIntervalSince1970 + 3600) * 1000)
        if case .ready(let token) = ClaudeUsage.choose(keychain: fresh, file: nil, keychainBlocked: false, keychainCancelled: false, force: false, now: now) {
            precondition(token == "live", "A sign-in with more than five minutes left is used as-is")
        } else { preconditionFailure("Fresh Claude sign-in was not kept") }
        let soon = credentials(access: "aging", refresh: "refresh-fixture", expiresAt: (now.timeIntervalSince1970 + 60) * 1000)
        if case .renew(let refresh, let scopes, true, false) = ClaudeUsage.choose(keychain: soon, file: nil, keychainBlocked: false, keychainCancelled: false, force: false, now: now) {
            precondition(refresh == "refresh-fixture" && scopes == ["user:inference", "user:profile"], "An expiring sign-in is renewed with its saved scopes")
        } else { preconditionFailure("Expiring Claude sign-in was not renewed") }
        let expired = credentials(access: "dead", refresh: nil, expiresAt: (now.timeIntervalSince1970 - 10) * 1000, scopes: [])
        if case .stop(let message) = ClaudeUsage.choose(keychain: expired, file: nil, keychainBlocked: false, keychainCancelled: false, force: false, now: now) {
            precondition(message == ClaudeUsage.expiredSignIn, "A sign-in without a refresh token still asks to run Claude Code")
        } else { preconditionFailure("Expired Claude sign-in without a refresh token was accepted") }

        let body = try JSONSerialization.jsonObject(with: ClaudeUsage.refreshBody(refreshToken: "refresh-fixture", scopes: ["user:inference", "user:profile"])) as? [String: String]
        precondition(body?["grant_type"] == "refresh_token" && body?["client_id"] == ClaudeUsage.clientID
                     && body?["refresh_token"] == "refresh-fixture" && body?["scope"] == "user:inference user:profile",
                     "Refresh request is Claude Code's public call and does not narrow scopes")
        let bare = try JSONSerialization.jsonObject(with: ClaudeUsage.refreshBody(refreshToken: "refresh-fixture", scopes: [])) as? [String: Any]
        precondition(bare?["scope"] == nil, "A sign-in with no scopes omits scope so the grant is unchanged")
        let parsed = try ClaudeUsage.refreshResult(from: Data(#"{"access_token":"next","refresh_token":"rotated","expires_in":3600}"#.utf8), status: 200)
        precondition(parsed.access == "next" && parsed.refresh == "rotated" && parsed.expiresIn == 3600, "Refresh response is parsed")
        do {
            _ = try ClaudeUsage.refreshResult(from: Data(#"{}"#.utf8), status: 401)
            preconditionFailure("Rejected Claude refresh was accepted")
        } catch let error as UsageError {
            precondition(error.localizedDescription == ClaudeUsage.signInAgain, "A rejected refresh asks for claude /login")
        }

        let updated = try ClaudeUsage.applying(accessToken: "next", refreshToken: "rotated", expiresAtMs: (now.timeIntervalSince1970 + 3600) * 1000, to: fresh)
        let root = try JSONSerialization.jsonObject(with: updated) as? [String: Any]
        let oauth = root?["claudeAiOauth"] as? [String: Any]
        let kept = root?["mcpOAuth"] as? [String: Any]
        precondition(oauth?["accessToken"] as? String == "next" && oauth?["refreshToken"] as? String == "rotated"
                     && oauth?["subscriptionType"] as? String == "max" && kept?["kept"] as? Bool == true,
                     "Refresh replaces only the rotating fields")
        let scopes = oauth?["scopes"] as? [String]
        precondition(scopes == ["user:inference", "user:profile"], "Saved scopes survive a refresh")
        precondition(ClaudeUsage.savePlan(expectedRefresh: "refresh-fixture", current: fresh) == .write, "A matching refresh token can be replaced")
        let replaced = credentials(access: "theirs", refresh: "refresh-other", expiresAt: (now.timeIntervalSince1970 + 3600) * 1000)
        precondition(ClaudeUsage.savePlan(expectedRefresh: "refresh-fixture", current: replaced) == .adopt("theirs"),
                     "A refresh token Claude Code already replaced is not overwritten")

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cadence-claude-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent(".credentials.json").path
        try fresh.write(to: URL(fileURLWithPath: path), options: .atomic)
        let saved = try ClaudeUsage.commit(accessToken: "next", refreshToken: "rotated", expiresIn: 3600, expectedRefresh: "refresh-fixture",
                                           fromKeychain: false, updateFile: true, allowPrompt: false, now: now, filePath: path,
                                           readKeychain: { nil }, writeKeychain: { _, _ in false })
        precondition(saved == "next", "A file-backed refresh returns the new access token")
        let stored = ClaudeUsage.snapshot(from: try Data(contentsOf: URL(fileURLWithPath: path)))
        precondition(stored?.access == "next" && stored?.refresh == "rotated"
                     && stored?.expiresAt == now.addingTimeInterval(3600),
                     "The credentials file receives the rotated sign-in")
        try replaced.write(to: URL(fileURLWithPath: path), options: .atomic)
        let adopted = try ClaudeUsage.commit(accessToken: "ours", refreshToken: "rotated", expiresIn: 3600, expectedRefresh: "refresh-fixture",
                                             fromKeychain: false, updateFile: true, allowPrompt: false, now: now, filePath: path,
                                             readKeychain: { nil }, writeKeychain: { _, _ in false })
        precondition(adopted == "theirs", "A lost race uses Claude Code's newer access token")
        let unchanged = ClaudeUsage.snapshot(from: try Data(contentsOf: URL(fileURLWithPath: path)))
        precondition(unchanged?.refresh == "refresh-other", "A lost race leaves Claude Code's credentials file unchanged")
        do {
            _ = try ClaudeUsage.commit(accessToken: "next", refreshToken: "rotated", expiresIn: 3600, expectedRefresh: "refresh-fixture",
                                      fromKeychain: true, updateFile: false, allowPrompt: false, now: now, filePath: path,
                                      readKeychain: { fresh }, writeKeychain: { _, _ in false })
            preconditionFailure("A rotated keychain sign-in was used without being saved")
        } catch let error as UsageError {
            precondition(error.localizedDescription == ClaudeUsage.saveFailed, "A failed save does not keep the unsaved access token")
        }
    }
}
