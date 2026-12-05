# Provider quota readings

Quota reading is optional, disabled by default for every provider, and only happens when the viewer is open and the user requests a reading. It never sends a prompt or modifies a provider account.

- Codex: use its documented [App Server rate-limit RPC](https://developers.openai.com/codex/app-server/), with a read-only process and no thread or tool requests.
- OpenCode Go: use the [documented Go usage endpoint](https://opencode.ai/docs/console/go/#usage) with the local Go API key, only sent to OpenCode. Redirects are rejected; no request or credential is recorded.
- Claude Code: use the documented [statusline rate-limit fields](https://code.claude.com/docs/en/statusline) or explicitly read quota text displayed by a live Claude terminal. The undocumented OAuth endpoint is not used, consistent with the [credential-use rules](https://code.claude.com/docs/en/legal-and-compliance). No Claude credentials are read.

For Claude, the optional repository helper `scripts/export-claude-quota.py` accepts the statusline JSON from Claude Code on stdin and writes only rate-limit percentages, reset timestamps and observation time to the private local file `~/.notchly/claude-quota.json`. Add the helper to a statusline only if you choose to do so; Notchly never edits Claude settings. If it is the entire statusline command, it prints the short quota labels; existing custom statuslines can keep their own formatting and pipe a copy of the documented input to the helper. Alternatively, open `/usage` in Claude and explicitly read the visible quota from Notchly. Human-formatted reset text is not converted into inferred timestamps.

The viewer shares one in-memory cache across panes, honors cooldown and Retry-After, marks old readings and clears displayed data when a provider is disabled. The optional Claude producer file contains only aggregate values; remove it or stop configuring the producer to stop retaining those values. No authenticated provider calls are made by automated tests.
