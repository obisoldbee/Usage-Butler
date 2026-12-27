# Notices

Usage-Butler is an independent, unofficial open-source project. It is not affiliated with, endorsed by, sponsored by, or maintained by OpenAI, MiniMax, ByteDance, Volcano Engine, Feishu, Lark, or Google.

OpenAI, Codex, MiniMax, Volcano Engine, Ark, Feishu, Lark, Google Antigravity, and all related product names, logos, and trademarks are the property of their respective owners. Their use in the interface and documentation is solely to identify compatible services. These third-party marks are outside this project's MIT license.

The Antigravity card uses the unmodified [Antigravity product mark from Google](https://antigravity.google/assets/image/antigravity-logo.png).

The `codex`, `mmx`, `arkcli`, `agy` (Antigravity), and optional `lark-cli` command-line tools are not included in this repository. Users must obtain, install, authenticate, and use them separately under the terms and licenses published by their respective providers or maintainers.

Quota checks are read-only by default. When an automatic wake-up or a manual test calls a model, it sends the locally saved prompt to the selected model service through `codex`, `mmx`, or `agy`. The call may consume account quota. Manual tests report results locally. When configured, an automatic wake-up can send a reply excerpt and updated quota times or a failure notice to the selected Feishu chat through `lark-cli`.

Third-party services may change their interfaces, availability, subscription terms, or usage policies independently of this project.

The Grok Bot Cursor session and Sand endpoint adapter refers to CursorAppAuth.swift,
CursorSandUsage.swift, and CursorStatusProbe.swift from steipete/CodexBar at commit
910dc82e78e212f8904f3725a756ad03fa86c551, Copyright (c) 2026 Peter Steinberger.
Its MIT license is retained in docs/licenses/CodexBar-MIT.txt. Usage-Butler uses its
own consent, request isolation, response validation, and quota presentation; it does
not install CodexBar or import its browser-cookie and persistence mechanisms.
