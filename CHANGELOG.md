# Changelog

Notable changes in each version. 中文：[CHANGELOG.zh-CN.md](CHANGELOG.zh-CN.md)

## 0.9.0

- iPhone and iPad: first version of the app for iOS, built from the same code. Not on the App Store yet; it can be built and installed from source with `pnpm ios:install`.
- Layout follows the screen width: one pane at a time on a phone, list and editor side by side with a slide-out sidebar on a foldable's inner screen or an iPad in portrait. Folding and unfolding keeps the open note in view.
- iCloud: the app now has its own iCloud container. On iPhone the library lives there automatically; on the Mac, "Move to iCloud Drive" points to the same place once the container exists, so both use one library and the system syncs it.
- Files that another device added are downloaded as soon as they show up.
- Moving the library to another location now shows progress, downloads files that are only in iCloud first, and can be resumed if interrupted.
- New notes open immediately, even while the library is still being checked against disk right after launch.
- Touch devices get a glass look: round floating buttons and capsules, text scrolling under a blurred editor header, a floating sidebar drawer and panels.
- iPhone: on a foldable held in landscape, where the system moves the status bar to the side, the editor's buttons stack below it in the same rail and the text uses the full height. Screen geometry (safe area, occluded regions, side of the vertical bar) is read from the system.
- Touch: swipe a note left for Pin, Encrypt and Delete; press and hold, then drag, to reorder. Scrolling the list no longer starts a drag.
- Fixed: typing and then opening another note within a fraction of a second could write the first note's text into the second one. Changes are now saved to the note they were typed in.
- Fixed: a heading that starts with a space showed up as `&#x20;` in the note list.

## 0.8.3

- Updates can also be fetched from a mirror in mainland China when GitHub cannot be reached.

## 0.8.2

- The built-in user guide now follows the interface language even when it was installed by an earlier version. A guide you edited, or a folder you added your own notes to, is still left alone.

## 0.8.1

- Moving a note to the Trash now shows an Undo button for a few seconds; ⌘Z works too.
- PDF export and print no longer stall on long notes with many images, and large images are no longer missing from the result.
- The Restore and Delete Permanently buttons in the Trash no longer wrap in English.
- Switching the language no longer freezes the window.

## 0.8.0

First public release.

### Notes

- Notes are plain Markdown files in a folder you choose. Live editor with a source mode, outline, tables, task lists, code blocks and `==highlight==`.
- Folders, tags with nesting, pinning, manual ordering, multi-select with batch actions, trash with restore.
- Full-text search across all notes (works for Chinese), find and replace inside a note.
- Version history for every note, with line-by-line comparison and restore. History stays on this Mac.
- Encrypted notes (AES-256-GCM, key derived with Argon2id).
- Export to PDF, Word, HTML and Markdown bundles. Paste from Bear keeps headings, lists and images.
- Seven themes, light and dark appearance, editor zoom, resizable panes.
- English and Simplified Chinese interface, with a built-in user guide in both languages.

### Vault and projects

- Encrypted storage for API keys, LLM keys, accounts, certificates and identity documents, with Touch ID unlock.
- LLM keys are recognized from their prefix. Keys can be copied as `.env` lines. Reminders before keys and documents expire.
- Identity documents are read from a photo on device.

### Project documents for AI coding

- Built-in MCP server (`app mcp`) for Claude Code, Cursor and other MCP clients.
- Documents carry a status: current, draft, superseded or archived. Superseded and archived documents are folded away.
- Scan a repository for Markdown files and import them. Originals are copied, never moved.
- Agents are confined to the document folders of the project they were started in.

### Sync and AI (optional)

- iCloud Drive.
- Google Drive with your own OAuth client (experimental).
- AI assistant with your own API key for OpenAI, Anthropic, Gemini, DeepSeek, Qwen, OpenRouter and compatible endpoints.
- Image hosting on your own S3-compatible storage.

### Updates

- Checks for new versions automatically and installs them after verifying their signature. Can be turned off in Settings → General.
- After an update, the first launch shows what changed; it stays available under the Help menu.

### Security

- Reviewed before release; see [SECURITY.md](SECURITY.md) for how to report problems and for known limitations.
