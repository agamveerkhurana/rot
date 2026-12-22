import RotCore
import RotPlatform
import Darwin
import Foundation
import Testing

@Suite("RotPlatform Infrastructure")
struct RotPlatformTests {
    @Test("SingleInstanceLock prevents second concurrent lock and releases cleanly")
    func singleInstanceLock() throws {
        let paths = StoragePaths.testRoot(name: "lock-\(UUID().uuidString.lowercased())")
        defer { try? FileManager.default.removeItem(at: paths.rootDirectory.deletingLastPathComponent()) }
        try paths.ensureDirectories()

        let first = try SingleInstanceLock.acquire(at: paths.lockFileURL)
        #expect(first != nil)

        let second = try SingleInstanceLock.acquire(at: paths.lockFileURL)
        #expect(second == nil)

        first?.release()

        let third = try SingleInstanceLock.acquire(at: paths.lockFileURL)
        #expect(third != nil)
        third?.release()
    }

    @Test("InMemorySecretStore supports full SecretStoring CRUD lifecycle")
    func secretStoreCRUD() async throws {
        let vault = InMemorySecretStore()
        #expect(await vault.contains(account: "gemini") == false)
        try await vault.set(account: "gemini", secret: "test-value")
        #expect(await vault.contains(account: "gemini") == true)
        #expect(try await vault.get(account: "gemini") == "test-value")
        #expect(try await vault.listAccounts() == ["gemini"])
        try await vault.delete(account: "gemini")
        #expect(try await vault.get(account: "gemini") == nil)
    }

    @Test("SQLiteDatabase FTS5 search strictly isolates screen_free=0 rows and supports forget/export")
    func sqliteFTSAndScreenIsolation() async throws {
        let db = try SQLiteDatabase(inMemory: true)
        let now = Date().timeIntervalSince1970

        try await db.insertTurn(
            conversationId: "c1",
            role: "assistant",
            title: "Pump Lesson",
            content: "centrifugal impeller transfers angular momentum",
            screenContext: .off,
            createdAt: now - 600
        )
        try await db.insertTurn(
            conversationId: "c1",
            role: "assistant",
            title: "Secret Screen",
            content: "centrifugal secret password dashboard",
            screenContext: .current,
            createdAt: now - 60
        )

        let isolated = try await db.searchTurnsFTS(query: "centrifugal", screenFreeOnly: true)
        #expect(isolated.count == 1)
        #expect(isolated.first?.title == "Pump Lesson")
        #expect(isolated.first?.screenFree == true)

        let all = try await db.searchTurnsFTS(query: "centrifugal", screenFreeOnly: false)
        #expect(all.count == 2)

        // Forget last 5 minutes removes the second turn only.
        try await db.forgetSince(timestamp: now - 300)
        let afterForget = try await db.searchTurnsFTS(query: "centrifugal", screenFreeOnly: false)
        #expect(afterForget.count == 1)

        let exported = try await db.exportAllJSON()
        #expect(!exported.isEmpty)
        await db.close()
    }

    @Test("SQLiteDatabase unified schedules/job_runs/job_events enforce transitions and unattended caps")
    func sqliteUnifiedJobSchema() async throws {
        let db = try SQLiteDatabase(inMemory: true)
        let now = Date().timeIntervalSince1970

        try await db.execute(
            """
            INSERT INTO schedules (id, name, prompt, allow_cloud, max_risk_tier, created_at, updated_at)
            VALUES ('sched1', 'Morning Digest', 'Summarize notes', 0, 0, ?, ?);
            """,
            bindings: [.double(now), .double(now)]
        )

        // Even if caller asks for allowCloud=true/t2Sensitive on a schedule, DB enforces safe unattended caps.
        let run = try await db.enqueueJobRun(
            scheduleId: "sched1",
            sessionId: "s-sched",
            kind: "digest",
            prompt: "Summarize notes",
            allowCloud: true,
            maxRiskTier: .t2Sensitive,
            now: now
        )
        #expect(run.allowCloud == false)
        #expect(run.maxRiskTier == .t0Read)
        #expect(run.state == .queued)

        try await db.transitionJobRun(id: run.id, to: .running, now: now + 1)
        let evt = try await db.appendJobEvent(jobRunId: run.id, eventType: "step.start", riskTier: .t0Read, now: now + 2)
        #expect(evt.seq == 1)
        try await db.transitionJobRun(id: run.id, to: .pausedConfirm, now: now + 3)
        try await db.transitionJobRun(id: run.id, to: .running, now: now + 4)
        try await db.transitionJobRun(id: run.id, to: .succeeded, resultSummary: "ok", now: now + 5)

        let finalRun = try await db.fetchJobRun(id: run.id)
        #expect(finalRun?.state == .succeeded)
        #expect(finalRun?.resultSummary == "ok")

        await #expect(throws: AppError.self) {
            try await db.transitionJobRun(id: run.id, to: .running, now: now + 6)
        }
        await db.close()
    }

    @Test("SidecarSupervisor rejects socket paths exceeding macOS 103-byte sun_path limit")
    func sidecarRejectsTooLongSocketPath() async throws {
        let tooLong = URL(fileURLWithPath: "/tmp/" + String(repeating: "a", count: 110) + ".sock")
        let supervisor = SidecarSupervisor(config: SidecarConfig(
            executablePath: "/usr/bin/true",
            socketURL: tooLong
        ))
        await #expect(throws: AppError.self) {
            try await supervisor.start()
        }
    }

    @Test("SidecarSupervisor binds UDS death pact and cleanly terminates child process group")
    func sidecarDeathPactAndStop() async throws {
        let paths = StoragePaths.testRoot(name: "sc-\(UUID().uuidString.prefix(8).lowercased())")
        defer { try? FileManager.default.removeItem(at: paths.rootDirectory.deletingLastPathComponent()) }
        try paths.ensureDirectories()

        // Tiny Python child binds AF_UNIX socket from ROT_SIDECAR_SOCKET and exits on stdin EOF.
        let script = """
        import os, socket, sys, threading
        path = os.environ["ROT_SIDECAR_SOCKET"]
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.bind(path)
        os.chmod(path, 0o600)
        s.listen(4)
        def watch():
            sys.stdin.buffer.read()
            os._exit(0)
        threading.Thread(target=watch, daemon=True).start()
        while True:
            conn, _ = s.accept()
            conn.close()
        """
        let supervisor = SidecarSupervisor(config: SidecarConfig(
            executablePath: "/usr/bin/python3",
            arguments: ["-c", script],
            socketURL: paths.sidecarSocketURL
        ))

        try await supervisor.start()
        guard case .running(let pid) = await supervisor.state else {
            Issue.record("Expected running sidecar state")
            return
        }

        var connected = false
        for _ in 0..<40 {
            if await supervisor.pingSocket(timeoutMilliseconds: 100) {
                connected = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(connected == true)

        await supervisor.stop(graceMilliseconds: 1000)
        #expect(await supervisor.state == .stopped)
        #expect(FileManager.default.fileExists(atPath: paths.sidecarSocketURL.path) == false)
        // Confirm child process is gone.
        #expect(kill(pid, 0) != 0)
    }

    @Test("DiagnosticLogger redacts secrets before storing in ring buffer")
    func diagnosticLoggerRedaction() throws {
        let logger = DiagnosticLogger(category: "test")
        logger.info("auth.check", detail: "Authorization: Bearer supersecretvalue1234567890")
        let data = try DiagnosticLogger.exportRedactedJSON()
        let text = String(decoding: data, as: UTF8.self)
        #expect(!text.contains("supersecretvalue1234567890"))
        #expect(text.contains("[REDACTED]"))
    }
}
