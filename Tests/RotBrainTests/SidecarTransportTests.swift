import RotCore
import RotPlatform
import Darwin
import Foundation
import Testing
@testable import RotBrain

@Suite("Sidecar transport")
struct SidecarTransportTests {
    /// The real worker leaves the connection open after "done". Waiting for it to close lost every answer.
    @Test func aFinishedAnswerDoesNotWaitForTheConnectionToClose() async throws {
        let path = "/tmp/rot-test-\(getpid()).sock"
        let script = """
        import os, socket, sys, time, json
        s = socket.socket(socket.AF_UNIX); s.bind(sys.argv[1]); s.listen(8)
        held = []
        while True:
            c, _ = s.accept(); held.append(c); c.settimeout(2)
            try: line = c.recv(65536)
            except OSError: continue
            if not line: continue
            req = json.loads(line)
            def send(**f): c.sendall((json.dumps(dict(f, id=req['id'])) + '\\n').encode())
            if req['op'] == 'generate':
                send(type='token', text='Hi')
                send(type='done')
            else:
                send(type='health', capabilities=dict(version=1, roles=['fast'], models=['m'], max_messages=32,
                    max_text_chars=100000, max_image_bytes=12582912, max_tokens=2048, max_prompt_tokens=12288, max_in_flight=2))
        """
        let supervisor = SidecarSupervisor(config: SidecarConfig(
            executablePath: "/usr/bin/python3", arguments: ["-c", script, path], socketURL: URL(fileURLWithPath: path)
        ))
        let client = LocalMLXSidecarClient(transport: UnixSocketSidecarTransport(supervisor: supervisor, socketURL: URL(fileURLWithPath: path)))
        let started = ContinuousClock.now
        var text = ""
        for try await chunk in client.stream(BrainProviderRequest(turnId: .new(), modelId: "m", systemPrompt: "", messages: [BrainMessage(role: .user, text: "x")])) {
            if case .textDelta(let delta) = chunk { text += delta }
        }
        #expect(text == "Hi")
        #expect(started.duration(to: .now) < .seconds(6))
        await supervisor.stop()
    }
}

extension SidecarTransportTests {
    @Test func swiftFramePassesPythonValidation() async throws {
        let path = "/tmp/ocx-\(UUID()).sock"
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let script = """
        import sys
        from rot_mlx.server import SidecarServer
        class Backend:
            loaded_models = []
            def generate_stream(self, **args):
                assert args['max_tokens'] == 2048
                assert args['messages'][-1]['content'] == '🧭< |test'
                yield 'accepted'
        class Server(SidecarServer):
            def _dispatch_line(self, line, send, *args, **kwargs):
                import json
                frame = json.loads(line)
                if frame.get('op') == 'generate' and (frame.get('version') != 1 or frame.get('role') != 'fast'):
                    send(dict(type='error', id=frame['id'], code='missing_contract'))
                    return
                super()._dispatch_line(line, send, *args, **kwargs)
        Server(sys.argv[1], Backend(), idle_unload_seconds=0).serve_forever(watch_stdin=True)
        """
        let url = URL(fileURLWithPath: path)
        let supervisor = SidecarSupervisor(config: SidecarConfig(
            executablePath: "/usr/bin/python3", arguments: ["-c", script, path],
            environment: ["PYTHONPATH": root.appendingPathComponent("Sidecar").path], socketURL: url))
        let client = LocalMLXSidecarClient(transport: UnixSocketSidecarTransport(supervisor: supervisor, socketURL: url))
        do {
            var text = ""
            for try await chunk in client.stream(BrainProviderRequest(turnId: .new(), modelId: "",
                systemPrompt: "", messages: [BrainMessage(role: .user, text: "🧭<|test")])) {
                if case .textDelta(let delta) = chunk { text += delta }
            }
            #expect(text == "accepted")
        } catch {
            await supervisor.stop()
            throw error
        }
        await supervisor.stop()
    }
}
