import RotCore
import RotPlatform
import Foundation

public struct ScheduleRecord: Codable, Equatable, Sendable, Identifiable {
    public let id: String
    public let name: String
    public let prompt: String
    public let skill: String?
    public let cronExpr: String?
    public let timezone: String
    public let quietHoursJSON: String
    public let misfirePolicy: String
    public let allowCloud: Bool
    public let maxRiskTier: RiskTier
    public let maxCostUSD: Double?
    public let enabled: Bool
    public let nextRunAt: Double?
    public let lastRunAt: Double?
}

public struct QuietHours: Codable, Equatable, Sendable {
    public let start: String // "HH:MM"
    public let end: String   // "HH:MM"

    public init(start: String, end: String) {
        self.start = start
        self.end = end
    }

    public func isQuiet(at date: Date, timeZone: TimeZone = .current) -> Bool {
        guard let startMins = Self.minutes(from: start),
              let endMins = Self.minutes(from: end) else { return false }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let comps = cal.dateComponents([.hour, .minute], from: date)
        let nowMins = (comps.hour ?? 0) * 60 + (comps.minute ?? 0)
        if startMins == endMins { return false }
        if startMins < endMins {
            return nowMins >= startMins && nowMins < endMins
        } else {
            // Wraps midnight (e.g. 22:00 - 08:00)
            return nowMins >= startMins || nowMins < endMins
        }
    }

    private static func minutes(from hhmm: String) -> Int? {
        let parts = hhmm.split(separator: ":")
        guard parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]),
              (0...23).contains(h), (0...59).contains(m) else { return nil }
        return h * 60 + m
    }
}

/// Standard 5-field cron evaluator (`min hour dom month dow`) with zero external dependencies.
public struct CronSchedule: Equatable, Sendable {
    public let minutes: Set<Int>
    public let hours: Set<Int>
    public let daysOfMonth: Set<Int>
    public let months: Set<Int>
    public let daysOfWeek: Set<Int> // 0 = Sunday .. 6 = Saturday

    public init?(expression: String) {
        let fields = expression.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: " ").map(String.init)
        guard fields.count == 5,
              let min = Self.parseField(fields[0], range: 0...59),
              let hr = Self.parseField(fields[1], range: 0...23),
              let dom = Self.parseField(fields[2], range: 1...31),
              let mon = Self.parseField(fields[3], range: 1...12),
              let dow = Self.parseField(fields[4], range: 0...6, mapSevenToZero: true) else {
            return nil
        }
        self.minutes = min
        self.hours = hr
        self.daysOfMonth = dom
        self.months = mon
        self.daysOfWeek = dow
    }

    public func matches(_ date: Date, timeZone: TimeZone = .current) -> Bool {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.minute, .hour, .day, .month, .weekday], from: date)
        guard let m = c.minute, let h = c.hour, let d = c.day, let mo = c.month, let wd = c.weekday else { return false }
        let dow = (wd - 1) // Apple weekday: 1=Sun .. 7=Sat -> 0..6
        return minutes.contains(m) && hours.contains(h) && daysOfMonth.contains(d) && months.contains(mo) && daysOfWeek.contains(dow)
    }

    public func nextFireDate(after start: Date, timeZone: TimeZone = .current, maxSearchMinutes: Int = 60 * 24 * 366) -> Date? {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        guard let rounded = cal.date(bySetting: .second, value: 0, of: start) else { return nil }
        var candidate = rounded.addingTimeInterval(60)
        for _ in 0..<maxSearchMinutes {
            if matches(candidate, timeZone: timeZone) {
                return candidate
            }
            candidate = candidate.addingTimeInterval(60)
        }
        return nil
    }

    private static func parseField(_ field: String, range: ClosedRange<Int>, mapSevenToZero: Bool = false) -> Set<Int>? {
        var result = Set<Int>()
        for part in field.split(separator: ",").map(String.init) {
            if part == "*" {
                result.formUnion(range)
                continue
            }
            let stepSplit = part.split(separator: "/").map(String.init)
            guard stepSplit.count <= 2 else { return nil }
            let step = stepSplit.count == 2 ? (Int(stepSplit[1]) ?? -1) : 1
            guard step > 0 else { return nil }

            let base = stepSplit[0]
            let subRange: ClosedRange<Int>
            if base == "*" {
                subRange = range
            } else if base.contains("-") {
                let bounds = base.split(separator: "-").compactMap { Int($0) }
                guard bounds.count == 2 else { return nil }
                let lo = mapSevenToZero && bounds[0] == 7 ? 0 : bounds[0]
                let hi = mapSevenToZero && bounds[1] == 7 ? 0 : bounds[1]
                guard lo <= hi, range.contains(lo), range.contains(hi) else { return nil }
                subRange = lo...hi
            } else {
                guard var single = Int(base) else { return nil }
                if mapSevenToZero && single == 7 { single = 0 }
                guard range.contains(single) else { return nil }
                subRange = single...single
            }
            var v = subRange.lowerBound
            while v <= subRange.upperBound {
                result.insert(v)
                v += step
            }
        }
        return result.isEmpty ? nil : result
    }
}

/// Unified Scheduler & Job state manager using `RotPlatform.SQLiteDatabase`'s
/// `schedules`, `job_runs`, and `job_events` tables (C2 merged DDL).
/// Hard-enforces `allow_cloud = 0` and `max_risk_tier = .t0Read` defaults on scheduled jobs
/// (fixing v1's unattended auto-`share=True` bug!).
public actor JobScheduler {
    public let database: SQLiteDatabase
    public let maxConcurrentRuns: Int

    public init(database: SQLiteDatabase, maxConcurrentRuns: Int = 4) {
        self.database = database
        self.maxConcurrentRuns = max(1, maxConcurrentRuns)
    }

    public func createSchedule(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        prompt: String,
        skill: String? = nil,
        cronExpr: String? = nil,
        timezone: String = TimeZone.current.identifier,
        quietHours: QuietHours? = nil,
        misfirePolicy: String = "skip",
        allowCloud: Bool = false,
        maxRiskTier: RiskTier = .t0Read,
        maxCostUSD: Double? = nil,
        enabled: Bool = true,
        now: Date = Date()
    ) async throws -> ScheduleRecord {
        guard !name.trimmingCharacters(in: .whitespaces).isEmpty,
              !prompt.trimmingCharacters(in: .whitespaces).isEmpty else {
            throw AppError(code: .invalidInput, userMessage: "Schedule name and prompt are required.")
        }
        // Hard safety gate: unattended schedules cannot exceed T0 or silently share to cloud.
        let safeAllowCloud = false
        let safeTier: RiskTier = min(maxRiskTier, .t0Read)
        let tz = TimeZone(identifier: timezone) ?? .current
        let nextRun: Double?
        if let cronExpr {
            guard let cron = CronSchedule(expression: cronExpr) else {
                throw AppError(code: .invalidInput, userMessage: "Invalid cron expression: \(cronExpr)")
            }
            nextRun = cron.nextFireDate(after: now, timeZone: tz)?.timeIntervalSince1970
        } else {
            nextRun = nil
        }
        let quietJSON: String
        if let quietHours, let data = try? JSONEncoder().encode(quietHours) {
            quietJSON = String(decoding: data, as: UTF8.self)
        } else {
            quietJSON = "{}"
        }
        let ts = now.timeIntervalSince1970
        try await database.execute(
            """
            INSERT INTO schedules (
                id, name, prompt, skill, cron_expr, timezone, trigger_json, quiet_hours_json,
                misfire_policy, allow_cloud, max_risk_tier, max_cost_usd, document_ids_json,
                enabled, next_run_at, last_run_at, created_at, updated_at
            ) VALUES (?, ?, ?, ?, ?, ?, '{}', ?, ?, ?, ?, ?, '[]', ?, ?, NULL, ?, ?);
            """,
            bindings: [
                .text(id),
                .text(name),
                .text(prompt),
                skill.map(SQLiteValue.text) ?? .null,
                cronExpr.map(SQLiteValue.text) ?? .null,
                .text(tz.identifier),
                .text(quietJSON),
                .text(misfirePolicy),
                .int(safeAllowCloud ? 1 : 0),
                .int(Int64(safeTier.rawValue)),
                maxCostUSD.map(SQLiteValue.double) ?? .null,
                .int(enabled ? 1 : 0),
                nextRun.map(SQLiteValue.double) ?? .null,
                .double(ts),
                .double(ts)
            ]
        )
        return ScheduleRecord(
            id: id,
            name: name,
            prompt: prompt,
            skill: skill,
            cronExpr: cronExpr,
            timezone: tz.identifier,
            quietHoursJSON: quietJSON,
            misfirePolicy: misfirePolicy,
            allowCloud: safeAllowCloud,
            maxRiskTier: safeTier,
            maxCostUSD: maxCostUSD,
            enabled: enabled,
            nextRunAt: nextRun,
            lastRunAt: nil
        )
    }

    public func listSchedules() async throws -> [ScheduleRecord] {
        let rows = try await database.query("""
            SELECT id, name, prompt, skill, cron_expr, timezone, quiet_hours_json, misfire_policy,
                   allow_cloud, max_risk_tier, max_cost_usd, enabled, next_run_at, last_run_at
            FROM schedules ORDER BY created_at;
        """)
        return rows.compactMap { row in
            guard case .text(let id)? = row["id"],
                  case .text(let name)? = row["name"],
                  case .text(let prompt)? = row["prompt"],
                  case .text(let tz)? = row["timezone"],
                  case .text(let qh)? = row["quiet_hours_json"],
                  case .text(let misfire)? = row["misfire_policy"],
                  case .int(let ac)? = row["allow_cloud"],
                  case .int(let mr)? = row["max_risk_tier"],
                  let tier = RiskTier(rawValue: Int(mr)),
                  case .int(let enabled)? = row["enabled"] else { return nil }
            let skill: String? = { if case .text(let s)? = row["skill"] { return s } else { return nil } }()
            let cron: String? = { if case .text(let s)? = row["cron_expr"] { return s } else { return nil } }()
            let cost: Double? = { if case .double(let d)? = row["max_cost_usd"] { return d } else { return nil } }()
            let next: Double? = { if case .double(let d)? = row["next_run_at"] { return d } else { return nil } }()
            let last: Double? = { if case .double(let d)? = row["last_run_at"] { return d } else { return nil } }()
            return ScheduleRecord(
                id: id, name: name, prompt: prompt, skill: skill, cronExpr: cron, timezone: tz,
                quietHoursJSON: qh, misfirePolicy: misfire, allowCloud: ac == 1, maxRiskTier: tier,
                maxCostUSD: cost, enabled: enabled == 1, nextRunAt: next, lastRunAt: last
            )
        }
    }

    /// Evaluates due schedules and atomically enqueues `job_runs` (skipping cleanly during quiet hours).
    public func tick(now: Date = Date()) async throws -> [JobRunRecord] {
        let schedules = try await listSchedules()
        let ts = now.timeIntervalSince1970
        let runningRows = try await database.query("SELECT COUNT(*) AS cnt FROM job_runs WHERE state IN ('queued','running');")
        var activeCount = 0
        if case .int(let c)? = runningRows.first?["cnt"] { activeCount = Int(c) }

        var enqueued: [JobRunRecord] = []
        for sched in schedules where sched.enabled {
            guard activeCount < maxConcurrentRuns else { break }
            guard let nextAt = sched.nextRunAt, nextAt <= ts else { continue }
            let tz = TimeZone(identifier: sched.timezone) ?? .current
            let nextFire = sched.cronExpr.flatMap { CronSchedule(expression: $0)?.nextFireDate(after: now, timeZone: tz)?.timeIntervalSince1970 }

            let quietHours = try? JSONDecoder().decode(QuietHours.self, from: Data(sched.quietHoursJSON.utf8))
            let isQuiet = quietHours?.isQuiet(at: now, timeZone: tz) ?? false

            let run = try await database.enqueueJobRun(
                scheduleId: sched.id,
                sessionId: "schedule-\(sched.id)",
                kind: "routine",
                prompt: sched.prompt,
                screenFree: true,
                allowCloud: false,
                maxRiskTier: .t0Read,
                now: ts
            )
            if isQuiet {
                try await database.transitionJobRun(id: run.id, to: .skipped, resultSummary: "Skipped during quiet hours", now: ts)
                _ = try await database.appendJobEvent(jobRunId: run.id, eventType: "quiet_hours_skip", riskTier: .t0Read, now: ts)
            } else {
                _ = try await database.appendJobEvent(jobRunId: run.id, eventType: "scheduled_enqueue", riskTier: .t0Read, now: ts)
                activeCount += 1
            }

            try await database.execute(
                "UPDATE schedules SET last_run_at = ?, next_run_at = ?, updated_at = ? WHERE id = ?;",
                bindings: [.double(ts), nextFire.map(SQLiteValue.double) ?? .null, .double(ts), .text(sched.id)]
            )
            if let fresh = try await database.fetchJobRun(id: run.id) {
                enqueued.append(fresh)
            }
        }
        return enqueued
    }

    public func recoverOrphanedRuns(now: Date = Date()) async throws -> Int {
        let rows = try await database.query("SELECT id FROM job_runs WHERE state = 'running';")
        let err = AppError(code: .internalError, userMessage: "Previous run was interrupted by app restart.")
        var count = 0
        for row in rows {
            if case .text(let id)? = row["id"] {
                try await database.transitionJobRun(id: id, to: .failed, error: err, now: now.timeIntervalSince1970)
                _ = try await database.appendJobEvent(jobRunId: id, eventType: "crash_recovery", riskTier: .t0Read, now: now.timeIntervalSince1970)
                count += 1
            }
        }
        return count
    }
}
