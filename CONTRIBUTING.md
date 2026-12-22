# Helping with Rot

Bug reports, ideas and pull requests are all welcome.

**Reporting a bug.** Say what you asked for, what happened, your macOS version, and who you talk to (Claude Code, Gemini Live or Codex). Settings → Diagnostics has a report you can attach. Read it first, and leave out anything private.

**Changing the code.**

1. Build it as the README describes. `./Scripts/refresh-app.sh` builds, installs and reopens the app after each change.
2. Run `./Scripts/check.sh`. It needs no network, permissions or keys.
3. Add a test for what you changed.
4. Open a pull request that says what is different for the person using Rot.

**One firm rule.** Every mouse and keyboard step goes through `DriveCoordinator`, which decides what needs the user's approval. Nothing may act in someone's apps without it.

**Good places to start.** 3D models that come out wrong (send the sentence you said), apps where clicking misses, and other languages.
