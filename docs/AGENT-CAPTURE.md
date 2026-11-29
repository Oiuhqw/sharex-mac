# Capture screenshots and video from agents

This guide describes agent capture in version 0.2.1, build 9. Native validation and client compatibility evidence identify the tested build in the [validation report](AGENT-CAPTURE-VALIDATION.md). The release notes identify the final package and checksum.

ShareX can save PNG screenshots and silent H.264 MP4 recordings of a display, window, or rectangular display region. Claude Code and Codex use the same capture service through MCP. Scripts can use the command line. The menu-bar app owns each recording, so closing a command or reconnecting an agent does not end it.

## Set up once

1. Install this build of ShareX in Applications and open it.
2. Open **Settings > Agents** and enable local agent access.
3. Grant ShareX Screen Recording permission if the page shows that it is missing. Quit and reopen ShareX when macOS requires it.
4. Use the page's copy action for your agent client. Run that command in Terminal.
5. Start a new agent session and ask it to check ShareX capabilities and list capture targets.

Access starts disabled. Disable it in Settings to stop an agent recording and reject new agent capture commands. Manual recordings continue. A recording also has a stop action in the ShareX menu.

The registration commands for an app installed at the usual path are:

```sh
claude mcp add --transport stdio --scope user sharex -- /Applications/ShareX.app/Contents/MacOS/ShareX --agent mcp
codex mcp add sharex -- /Applications/ShareX.app/Contents/MacOS/ShareX --agent mcp
```

Settings uses the current app path, including correct quoting for spaces. No Node.js, Python, or FFmpeg installation is needed to run the capture service. The agent client itself must be installed.

## The access switch stops well-behaved clients only

The agent access switch is not a security boundary. A well-behaved agent client respects it. Any other process that runs as your macOS user can turn access on and capture the screen, and macOS shows no prompt. ShareX is ad-hoc signed and is not sandboxed, so it cannot protect this setting from a process of the same user. This is a known limit of this version.

Treat every program that you run as your macOS user as able to capture your screen through ShareX. To remove that ability, remove the ShareX entry from Screen Recording permissions in System Settings. Quitting ShareX is not enough, because the CLI starts the app again.

## Use MCP tools

MCP exposes eight tools: `capabilities`, `targets_list`, `screenshot`, `recording_start`, `recording_status`, `recording_stop`, `session_mark`, and `artifacts_list`. Each tool publishes its input schema. Supply the optional `requestID` UUID for mutations that may need a retry after reconnecting.

An MCP tool name is the operation name with `.` replaced by `_`. The CLI words, such as `sharex targets list`, do not change. The operation names in `capabilities.operations`, such as `targets.list`, do not change either. An MCP call with a dotted name, such as `targets.list`, fails as an unknown tool.

Clients add their own prefix when they show the tools to a model. Claude Code shows `mcp__sharex__targets_list`. Codex shows the namespace `mcp__sharex` with the member `targets_list`. To allow every ShareX tool in Claude Code, use `--allowedTools mcp__sharex`.

A successful `screenshot` call returns two content blocks in this order:

1. A text block that holds the JSON result. It equals `structuredContent`.
2. An `image/png` block that holds the new screenshot, so the model can see the capture.

If the longest side of the screenshot is more than 1568 pixels, the image block holds a copy scaled to 1568 pixels on the longest side. The PNG file on disk stays at full size. If ShareX cannot read the PNG, the result has the text block only, and the call still succeeds. Every other tool returns one text block. The CLI prints the JSON result only.

## Use the command line

Use **Install CLI** in the Agents page to install the `sharex` command in `~/.local/bin`. If that directory is not on your shell's `PATH`, use `~/.local/bin/sharex` directly. Installation refuses to replace an unrelated command.

```sh
~/.local/bin/sharex capabilities
~/.local/bin/sharex targets list
```

Each command prints one JSON response. A successful response has `ok: true` and a `result`. A failed response has `ok: false`, an `error` with a stable `code` and a message, and a `retry` value. See [Retry a request](#retry-a-request).

CLI exit codes are 0 for success, 1 for an operation failure, 2 for invalid arguments or version, 3 for disabled access or missing permission, 4 for a busy recorder, and 5 when ShareX cannot be reached, the connection is lost, or a reply or recording startup deadline passes. MCP reports tool failures through `isError` and the structured response.

Choose a target token from discovery. Tokens identify this app instance and expire after restart or a target change. Do not store them as long-term window identifiers.

```sh
TARGET='token-from-targets-list'
~/.local/bin/sharex screenshot --target "$TARGET"
~/.local/bin/sharex recording start --target "$TARGET" --duration 300
```

Save the `id` from the recording's `result` as the session ID. Wait for the start response before beginning the work that must appear in the video.

```sh
SESSION='session-id-from-start-result'
~/.local/bin/sharex session mark --session "$SESSION" --label 'Started validation'
~/.local/bin/sharex screenshot --target "$TARGET" --session "$SESSION"
~/.local/bin/sharex session mark --session "$SESSION" --label 'Validation finished' --outcome passed
~/.local/bin/sharex recording stop --session "$SESSION"
~/.local/bin/sharex artifacts list --session "$SESSION"
```

Put stop in your test runner's cleanup or `finally` block. A reported test outcome is a marker. It does not certify the recording or change whether capture completed.

For a display region, add `--region x,y,width,height`. These coordinates are logical points measured from the selected display's top-left corner. Window targets do not accept a region. Artifact metadata gives the output dimensions in pixels.

```sh
~/.local/bin/sharex screenshot --target "$TARGET" --region 100,80,800,600
```

## Record a click-through

These functions are in the development source. They are not in the downloadable 0.2.1 package.

ShareX records the screen. It does not click or type. Give the agent a second tool for that work, such as a browser driver for a web application or a device driver for a simulator. The agent uses the two tools together.

1. Open the application in a visible window on the Mac.
2. List the targets. A window target gives `display` and `displayRegion`.
3. Start the recording with `display` as the target and `displayRegion` as the region.
4. Add a marker before each step. Then do the step with the other tool.
5. Stop the recording in the cleanup of the run.

```sh
~/.local/bin/sharex targets list
SCREEN='display-value-of-the-window'
~/.local/bin/sharex recording start --target "$SCREEN" --region 60,40,1280,800
~/.local/bin/sharex session mark --session "$SESSION" --label 'Open the login page'
~/.local/bin/sharex session mark --session "$SESSION" --label 'Sign in' --outcome passed
~/.local/bin/sharex recording stop --session "$SESSION"
```

### Record the display region, not the window

`display` is the token of the display that holds the largest part of the window. `displayRegion` is the rectangle that the window covers on that display, as a `region` value in whole points. ShareX reads the window position when it lists the targets. If the window moves, list the targets again before the next recording.

A window target records that window only. Menus, pop-ups, file dialogs, and new windows are other windows, so the video does not show them. A window resize also stops a window recording, and that recording fails. A display region shows what a person sees in that rectangle, and a window resize does not stop it. Other windows that cover the rectangle appear in the video, so keep the application window in front. To include a menu that opens outside the window, make the region larger, or record the display.

### Markers become captions

When a recording completes, ShareX writes `capture.srt` next to `capture.mp4`. The file has one caption for each marker that the agent added during the video. A caption shows the label and the outcome, for example `Sign in [passed]`. It stays for 5 seconds, or until the next marker or the end of the video. The recording artifact gives the file in `captionsPath`.

VLC, IINA, and mpv load a caption file that has the name of the video. QuickTime Player does not. A recording with no marker in its video has no caption file. A marker that arrives after the stop is in the manifest only.

### Show the clicks

A browser driver or a device driver sends its clicks to the application directly. The real mouse pointer does not move, and ShareX cannot see those clicks. Let the driver show them. Highlight the element in the page before the click, or turn on the touch indicators of the simulator. Add a marker that names the step.

For clicks of the real mouse, add `--include-cursor` and `--show-clicks` to `recording start`. In MCP, set `includeCursor` and `showClicks`. macOS then draws the pointer and a ring at each click. `showClicks` needs macOS 15 or later. On macOS 14 the start returns `invalid_request`.

### Record more than one run

Up to four agent recordings can run at one time. `capabilities` gives the limit in `limits.maxConcurrentRecordings` and the active recordings in `activeSessionIDs`, oldest first. A start above the limit returns `busy`, and the message lists the active sessions. Each recording has its own session, markers, limits, and files.

A manual recording runs alone. While a person records, an agent start returns `busy`. While an agent records, a person cannot start a manual recording. The stop action in the ShareX menu stops every active recording.

## Retry a request

For a retryable mutation, generate a UUID and pass it with `--request-id`. After a lost connection, retry with the same request ID and the same arguments. ShareX returns the stored result and does not do the work twice. If you reuse the ID with different arguments while ShareX keeps the request record, ShareX returns `request_conflict`.

```sh
REQUEST_ID="$(uuidgen)"
~/.local/bin/sharex recording start --target "$TARGET" --request-id "$REQUEST_ID"
```

Every failed response has a `retry` value. It names the request ID to use when you try again. It does not promise that the next try succeeds. Read `code` and the message, and correct the cause first.

| `retry` | Meaning | Action |
| --- | --- | --- |
| `same_request_id` | ShareX stored no final result for this request ID. | Correct the cause, then send the same request again with the same ID. If the first try completed, ShareX returns its stored result. |
| `new_request_id` | This request ID is finished. ShareX returns the same result for it each time, or the ID belongs to a request with other arguments. | Use a new request ID for new work. |

ShareX stores a result for a request ID only when the request created a session or an artifact. If ShareX refuses a request before work begins, it stores nothing for that ID. The same `code` can therefore come with either `retry` value. For example, `permission_denied` before capture starts comes with `same_request_id`. `permission_denied` after ShareX created the session comes with `new_request_id`.

ShareX keeps a request record for 7 days. The first ShareX start after that time removes the record and its stored result. After the removal, a capture command (`screenshot`, `recording start`, `recording stop`, or `session mark`) that reuses a request ID that created a session returns `request_conflict` while that session is stored. ShareX does not change the session. Use a new request ID for new work.

If ShareX accepted a request and then quit or restarted before it stored a result, the request ID returns `interrupted` with `new_request_id`. That request never runs again.

## Evidence and recording behavior

The app saves evidence in private session directories. `capabilities` reports the session root. A session contains its source, timestamps, markers, capture state, and artifacts. A completed artifact includes its absolute path, dimensions, byte count, and SHA-256. Video artifacts also include duration. Wire dates use Foundation's Codable representation, seconds since 2001-01-01 UTC.

Start returns after the writer accepts the first complete frame. Stop waits for finalization and validation before returning a completed movie. Check `state` and artifact states as well as the command's `ok` field. A successful status query can describe a failed or interrupted recording.

In version 0.2.1, one recording can run at a time. In the development source, up to four agent recordings can run at one time, and a manual recording runs alone. See [Record more than one run](#record-more-than-one-run). Agents can add screenshots and markers to agent sessions. Agent stop, marker, and screenshot-attachment commands return `permission_denied` for a manual session, including after restart. Video defaults to 30 frames per second and a 30-minute limit. Requests can set up to two hours and two GiB. Output fits within 3840 by 2160 pixels with even dimensions and a preserved aspect ratio. The recorder reserves disk space and drops frames under encoder pressure instead of growing its queue. Status reports accepted and dropped frame counts.

A recording session also reports `longestSourceGapSeconds`. This is the longest time in which macOS delivered no new frame after the recording started. macOS delivers a frame only when the screen content changes, so a still screen gives a long value. A visible pause in a video of moving content has one of two causes. If the pause is as long as `longestSourceGapSeconds`, macOS delivered no frame, and the recorder lost none. If the pause is longer and `droppedFrames` is above zero, the recorder dropped frames under encoder pressure.

The app stops on target loss, resize, display geometry change, or scale change. Window movement is allowed. It does not switch to a different target. After an app crash or forced quit, unfinished sessions become interrupted. Partial files do not become completed artifacts.

Agent capture does not open the annotation editor, copy to the clipboard, activate the captured app, or change interactive capture preferences. Agent capture does not click or type in other applications. Audio, pause/resume, GIF, uploads, and remote access are outside this version. Multiple simultaneous recordings are in the development source only.

## Manage stored captures

ShareX keeps each session folder until you delete it. A screenshot without `--session` is a session of its own. No CLI command and no MCP tool deletes captures, so no ShareX operation deletes evidence. An agent that has a shell tool can still delete the session folders, because the files belong to your macOS user.

To delete old captures:

1. Open **Settings > Agents**.
2. Click **Delete Old Captures…**.
3. Read the confirmation text, `Delete N captures older than 30 days?`.
4. Click **Delete** to delete those captures, or click **Cancel** to keep them.

If no capture is older than 30 days, ShareX shows `No captures are older than 30 days.` instead. Click **OK**.

The status text in the same section shows `N captures stored`. **Delete** removes only the sessions that the confirmation text counted. The confirmation text counts a finished session (`completed`, `failed`, or `interrupted`) when its newest date is more than 30 days ago. The newest date is the latest of the session end time, the session creation time, and the creation time of each artifact. A finished session that holds a screenshot from the last 30 days stays. **Delete** never removes the active recording, a session that is not finished, or a folder that ShareX cannot read.

ShareX limits the number of stored sessions. `capabilities` reports the counts in `storage`:

- `sessionCount` is the number of stored sessions.
- `sessionLimit` is the maximum number of sessions.
- `unreadableSessions` is the number of session folders that ShareX skipped. ShareX counts these folders when storage starts. Storage starts at the first command other than `capabilities` while agent access is on, or when you press **Delete Old Captures…** in Settings. Before that, the value is 0.

When the limit is reached, a new capture returns `limit_reached`. Delete old captures in Settings, or delete session folders in the session root yourself. ShareX counts the folders on disk at each check, so you do not need to restart it.

When ShareX starts, it deletes request records that are older than 7 days. These records are a retry cache, not evidence. Session folders and their manifests stay.

If a session folder has the wrong mode, the wrong owner, or a bad manifest, ShareX skips that folder when it reads the session folders. The other sessions keep working. A request that names the skipped session returns `storage_failed`, and the message names the folder. Correct the folder, then retry. If storage fails to start, ShareX tries again on the next request.

## Troubleshooting

| Result | Action |
| --- | --- |
| `disabled` | Enable local agent access in ShareX Settings. |
| `permission_denied` | Grant ShareX Screen Recording permission, then reopen it if required. Then retry with the request ID that `retry` names. |
| `target_not_found` or `target_changed` | List targets again and select the intended source. |
| `busy` | The limit of recordings at one time is reached, or a person is recording. Wait for a recording to end, or stop one. Then retry with the same request ID. |
| `request_conflict` | Use the original arguments for a retry, or generate a new request ID for new work. If the message says that the request ID already created a session, the stored result is gone. Use a new request ID. |
| `limit_reached` | Read the message. For the session limit, delete old captures in **Settings > Agents**, or delete session folders yourself. Then retry. You do not need to restart ShareX. For the stored request limit, quit and reopen ShareX, then retry. When ShareX starts, it deletes request records that are older than 7 days. |
| `disk_full` | Free disk space, then retry with the request ID that `retry` names. |
| `storage_failed` | Read the folder path in the message. Make sure that your user owns the folder and that its mode is 700, for example with `chmod 700 '/path/from/message'`. Then retry. Other sessions keep working. |
| `interrupted` | ShareX stopped accepted work before it finished, because of a quit, a restart, maintenance, or a stop during recording startup. Preserve the failed session as incomplete evidence and start a new capture. |
| `startup_timeout` | The recording received no complete frame in 12 seconds. Make sure that the target is visible, then start a new recording. |
| `connection_lost` or `timeout` | The reply did not arrive. The request can be complete or in progress. Send the same request again with the same ID. ShareX returns the result and does not do the work twice. |
| `unavailable` | ShareX is not running, is closing, or cannot be reached. Open ShareX and check **Settings > Agents**. Then retry with the same request ID. |
| `unavailable` with the message `ShareX did not become available.`, after an update from version 0.2.0 | Quit ShareX and open it again. The app that started before the update listens at the old socket location, and the CLI and MCP modes of the updated app cannot reach it. |

Screen Recording permission belongs to the installed app and its signature. Replacing an ad-hoc signed build can require a new permission grant. An SSH session or a machine without a logged-in graphical desktop is not a screen-capture host.

The CLI and MCP modes reach the app through a socket in a private per-user folder. To find the socket, run:

```sh
echo "$(getconf DARWIN_USER_TEMP_DIR)sharex-agent/agent.sock"
```

The path does not depend on `TMPDIR`. Agent clients can change `TMPDIR` for the processes that they start, and the CLI still finds the app.

## Validate a build

Run the shared protocol and transport tests with:

```sh
swift test --package-path Packages/ShareXAgent
```

The native harness requires an installed Release app, its matching `xcodebuild -showBuildSettings -json` output, pregranted capture permission, enabled agent access, and a logged-in desktop. It refuses test-enabled app builds. Close the running ShareX instance so the harness can own its processes.

```sh
bash scripts/e2e-agent-capture.sh \
  --app /Applications/ShareX.app \
  --build-settings /absolute/path/agent-build-settings.json \
  --out /absolute/path/new-evidence-directory
```

Read `result.json` for passed, failed, and blocked checks. Exit code 3 means prerequisites blocked the run. The harness uses a separate visible test app and independently decodes media captured through production APIs. No generated image substitutes for native capture. Its MCP driver proves protocol behavior. The client gate covers real Claude Code and Codex.

The manual **Agent capture** workflow builds and installs Release, then runs this harness on an isolated macOS runner. A separate Accessibility driver opens Settings, enables access, installs and updates the CLI, copies both registration commands, stops a real recording, revokes access during another recording, and deletes old captures. Each gate writes its own report, so a setup failure cannot hide the media result.

The permission helper is restricted to disposable GitHub runners with SIP disabled. This setup does not validate the human permission flow. The media harness's resource samples are diagnostics, not a performance comparison.

The workflow also runs [actual-client checks](AGENT-CLIENT-EVALUATION.md). They run both registration commands, check that Claude Code connects to the ShareX MCP server, and drive Claude Code through MCP with a scripted model stand-in on loopback. No real model request and no credential is used. See the [validation report](AGENT-CAPTURE-VALIDATION.md) for the run of the commit under test and the coverage limits.

## Design references

The [original ShareX recorder](https://github.com/ShareX/ShareX/blob/v22.4.0/ShareX.ScreenRecordingLib/ScreenRecorder.cs) separates start, stop request, and completed output. [ShareX 22.4.0 defaults to native recording](https://github.com/ShareX/ShareX/blob/v22.4.0/ShareX/TaskSettings.cs#L406). This implementation applies those lifecycle ideas with ScreenCaptureKit and AVAssetWriter on macOS.

The [MCP stdio specification](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports#stdio) defines the agent transport. The CLI and MCP adapters share one operation catalog and one app-owned service. See the [architecture design](AGENT-CAPTURE-DESIGN.md) for ownership, retry, and output rules.
