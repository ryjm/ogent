# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Refresh the offline model picker and onboarding catalog to GPT-6.3 Astra,
  GPT-6.2 Sol, GPT-6.1 Terra, GPT-6 Luna, and Claude Fable 5.2, Opus 5.6,
  Sonnet 5.6, and Haiku 5.5 (provider documentation checked 2026-12-24).
  Update the shipped default and `edit` role to GPT-6.2 Sol, the `deep` role
  to Claude Fable 5.2, context windows, base pricing, and configuration
  examples. Preserve older IDs and aliases for saved pins, except Claude
  Opus 5.5: it is no longer shipped, so a saved pin on it falls through to
  the next model layer. Use `claude-opus-5-6` instead. Document the
  Responses API requirement for GPT-6 Astra, Sol, and Terra function tools
  and Haiku's long-context pricing tier. No provider login is needed to
  browse models.
- One-key response rating (`C-c . *`, `ogent-analytics-rate-response`):
  rate the response at point 1-5 via `read-char-choice` (two keystrokes
  total).  The engine stamps each completion's analytics row id into the
  request block drawer (`OGENT_COMPLETION_ID`) at record time -- fan-out
  members onto their own Response headlines -- so any response stays
  rateable after newer requests land; re-rating updates the same row and
  sets its outcome to `rated`.
- Per-model pricing and completion cost tracking:
  `ogent-analytics-model-pricing` maps model-id prefixes (longest prefix
  wins, covering dated variants) to USD per-mtok rates, with a starter
  table for the shipped registry.  Costs are computed at record time
  into the new `completions.cost_usd` column; unpriced models store
  NULL, never 0.  The analytics schema now migrates via an idempotent
  `user_version`-pragma pattern (`ogent-analytics--migrate-schema`),
  which also adds `completions.fanout_group`: the recorder accepts a
  trailing `:fanout-group` keyword, so every fan-out member's row
  carries its shared group id while plain requests record NULL.
- Structured issue editor (`ogent-issues-edit`, bound to `e` in the issue
  list, detail view, and `?` dispatch): a form-style buffer with read-only
  chrome, freely editable title/assignee/labels/description/design/
  acceptance-criteria/notes fields, and cycling pill controls for
  priority (P0-P4), type, and status (RET/SPC/mouse to cycle, digits for
  direct selection, `=` for completion).  The header line tracks unsaved
  fields live; `C-c C-c` submits only the changed fields through a single
  `br update`, `C-c C-r` reverts the field at point, and every teardown
  path (`C-c C-k`, `C-x k`) confirms before discarding unsaved work.  On
  update failure the buffer stays intact and editable.
  `ogent-issues-br-update` now supports title, type, assignee, design,
  acceptance criteria, notes, and label add/remove flags.
- GPT-5.6 model family (`gpt-5.6-sol`, `gpt-5.6-terra`, `gpt-5.6-luna`) and
  Claude Sonnet 5 in the model registry; `gpt-5.6-sol` is the new default.
- `ogent-model-picker` (`C-c . @`): an oh-my-pi style model cockpit for
  switching the session/buffer model, setting the default, assigning
  per-task model roles, pinning models onto Org subtrees, and browsing the
  registry as an Org table (`ogent-models-browse`).
- Model roles (`ogent-model-roles`): map tasks (`edit`, `codemap`, `fast`,
  `deep`) to models or alias roles, with per-project overrides via
  `ogent-project-model-roles` in `.ogent.el`.
- Layered model resolution (`ogent-models-effective`): inherited
  `OGENT_MODEL` Org property > task role > gptel session model > project
  model > default.  Org Babel blocks accept `@role` designators in `:model`
  and honor the inherited property.
- Official model aliases resolve everywhere via `:aliases` registry
  metadata and `ogent-models-canonical-id`: `gpt-5.6` canonicalizes to
  `gpt-5.6-sol` and `claude-haiku-4-5` to its dated id, across explicit
  requests, roles, session state, project settings, and Babel.
- Claude Fable 5 (`claude-fable-5`) is now fully supported: shipped
  Anthropic registry entries declare `media`/`tool-use`/`cache`
  capabilities so tool calling, image input, and prompt caching work
  even on gptel releases that predate the model (older gptel would
  otherwise silently drop tools from requests).
- Armory display buffers now share Magit-style section chrome through
  `ogent-ui-section`: one header-line contract, section navigation,
  point-preserving refresh, shared jump prefix, and `C-u g` force refresh
  semantics across Home, status, agents, jobs, tasks, conversations,
  search, apps, org chart, and the Zen review dashboard.
- Added a stamp-based `ogent-armory-cache` for Armory data fetches, keyed
  by root and data kind and invalidated by durable Org/app file mtimes.
- Zen transcripts now expose a `?` dispatch menu, direct run navigation,
  review target selection, result-density cycling, and a sectioned review
  dashboard using the shared ogent section UI.
- Claude Opus 5 (`claude-opus-5`) in the model registry, the onboarding
  Anthropic catalog, and the analytics pricing table ($5/$25 per MTok,
  1M-token context window), with `media`/`tool-use`/`cache` capabilities
  declared so tools, image input, and prompt caching work on gptel
  releases that predate the model.
- `:tools-request-params` registry key: request parameters merged over
  `:request-params`, but only for requests that carry function tools.
  Bound per request through `gptel--request-params`, never written onto
  the shared gptel model symbol.

### Changed
- Handle slugs keep letters of every script: a heading `Über uns` is now
  `@über-uns` instead of `@ber-uns`.
- Large documents and trees respond faster.  Sending a prompt with handles
  no longer parses the buffer once per handle, completing them reads less of
  it, and structured grep no longer starts one process per file.
  `make bench` measures these paths (see CONTRIBUTING.md).
- Onboarding model catalogs now resolve from `ogent-model-registry` (single
  source of truth) instead of duplicating ids and descriptions.
- Bumped minimum transient to 0.13.5 and Org to 9.8.7.
- Claude Opus 4.8 is described as the previous Opus generation, matching
  its move to Anthropic's legacy-models table.
- Armory CLI adapters offer current model ids: GPT-6.2 Sol first for Codex,
  the documented `--model` values for Copilot, and the Gemini 4 model codes
  for Gemini. The Armory demo default model is `gpt-6.2-sol`.

### Fixed
- A GPT-6 Astra request with tools on a Chat Completions backend now stops
  before HTTP with the same actionable Responses API error as GPT-6.1 Sol,
  instead of failing at the provider.
- OpenAI pricing corrected against the published rates: GPT-5.6 Sol is
  $5/$30 per MTok (was $4/$20), and GPT-5.5 pro requests above 272K input
  tokens use the documented $60/$270 long-context rates.
- `ogent-model-unpin` is scope-aware: it deletes a direct heading pin
  silently, asks before removing an inherited ancestor pin or the
  file-wide keyword at its source, and works under subtree narrowing.
- An Anthropic backend with neither a live OAuth token nor a resolvable
  API key now signals `Anthropic auth unavailable for <backend>` and
  names `M-x ogent-claude-code-login`, instead of returning no headers
  and letting the request come back as an opaque 401.  This is the state
  a dedicated OAuth-only backend reaches when its token expires:
  `ogent-anthropic-oauth--install-backend-header' installs the shared
  header function permanently on the first OAuth request, and its
  non-OAuth branch previously swallowed the missing-key error.  The
  x-api-key branch is untouched for backends that really do have a key.
- Requests to the `gpt-5.6` family no longer fail with `400 Function
  tools with reasoning_effort are not supported for <model> in
  /v1/chat/completions`.  The three `gpt-5.6` registry entries declare
  `:tools-request-params (:reasoning_effort "none")`, which the dispatch,
  inline-edit, codemap, and Armory native send paths bind only when tools
  actually ride along; tool-free requests keep full reasoning effort.
  Verified against api.openai.com: sol/terra/luna all reject tools with
  any reasoning effort, and `gpt-5.5`, `gpt-5.4`, `gpt-5.4-mini`,
  `gpt-5.4-nano`, and `gpt-4.1` need no override.
- Anthropic pricing corrected against the published rate card: Claude
  Fable 5 is $10/$50 per MTok (was $5/$25) and Claude Opus 4.8 is $5/$25
  (was $15/$75, the retired Opus 4.1 rate), so recorded completion costs
  stop under- and over-reporting those models.
- Inline edit and Org Babel requests now surface the ogent registry to
  gptel before dispatch (`ogent-gptel-ensure-model-on-backend` plus
  `ogent-models-apply-gptel-props`), like every other send path.  A
  model id newer than the bundled gptel - Claude Opus 5 on an older
  gptel, for instance - no longer sanitizes to the backend's fallback,
  and the entry's `:capabilities` and `:request-params` reach gptel.
- The model registry browser remembers the buffer it was opened from,
  so refreshing or switching from inside it keeps reporting that
  buffer's effective model (including `OGENT_MODEL` pins).
- The picker's roles header wraps at token boundaries using the live
  transient window width instead of hard-wrapping mid-model-id.
- An explicit `@role` typo in a Babel `:model` header signals a user
  error instead of silently running the default model; an invalid
  `OGENT_MODEL` property binds nothing, so resolution falls through to
  the next layer and the picker reports the true source.
- Anthropic OAuth (Claude Pro/Max) requests now work with current gptel releases: the request and curl-args advice tolerate gptel's widened function arities, and the backend emits Bearer OAuth headers instead of leaking the default `x-api-key` header.
- Magit-Section 4.5.0+ compatibility: collapsible-section visibility indicators use the new `magit-section-visibility-indicators` variable when present, falling back to the deprecated singular variable on older Magit.
- Armory transient dispatch menus no longer rely on `transient-define-group`
  or named group references, so CI works with older Transient packages while
  keeping the shared jump menu generated from one project macro; shared
  section macros also avoid sandbox-only byte-compile warnings when Magit is
  absent.
- `make lint` is green again: removed an invalid `declare-function` for
  the `magit-insert-section` macro, kept EIEIO's compile-time slot
  validation out of the runtime-only edit-diff section classes, and
  repointed org-roam/flycheck/evil forward declarations at their real
  defining files (struct accessors and macro-generated commands are
  declared file-only).
- Theme visual feedback no longer uses `cl-return-from` in plain `defun`
  bodies when animations are disabled, and every `ogent-theme-*` face now
  carries a terminal fallback `:inherit` clause.
- Zen review badges and request labels use semantic `ogent-theme-*` faces,
  and active-run animation ticks now stay scoped to visible Zen buffers
  that still contain active request headings.
- Requests stay open while a model sends reasoning.  The first reasoning
  chunk used to end the request and drop the answer in chat, inline edits,
  codemaps and Babel blocks.  Reasoning itself is still not shown.
- Narrowing no longer changes what a request sends or where its answer goes.
  Streaming, tool results and status updates went into the visible region,
  a narrowed subtree lost its context, and saving a narrowed session
  replaced the file with the visible part.
- Streamed emphasis such as `*bold*` is no longer turned into headings when
  it arrives in pieces.  Responses that end in a table finish normally, and
  source blocks containing pipes are left as they are.
- Prompts and tool output containing headings, `:END:` or `#+end_src` lines
  stay inside their block or drawer.
- Reviewing responses with `C-c . ]`, `[`, `z` and `x` no longer deletes text
  it should not.  Accepting a response could delete responses in another
  buffer or the answers to later questions, and kept the first response
  instead of the one at point.  Responses that arrive later are included.
- Answers to a `Question` heading keep the model's headings below their
  `Response`, wherever the buffer is narrowed.
- `ogent-notify-on-completion` and `ogent-after-completion-hook` work; no
  request ever ran them.
- Follow-up prompts send only what the model wrote, without error blocks of
  failed exchanges.
- Sessions are saved as UTF-8 and reload with their keywords, NUL characters
  and unsaved edits intact.
- `edit_file` keeps line endings, byte order marks, the file's encoding and
  terminal escapes.  Bytes that are not valid text no longer make the whole
  request fail.
- Handles end before a colon, are not read from email addresses, and also
  match a heading's `ID` property.
- Globs below directories such as `app/[slug]` find files, and tools accept
  lists of thousands of items.
- The handle and issue dependency graphs stop at their maximum depth instead
  of failing with `no-catch`, and list shared handles once.
- Tool events with alists, line breaks or long values are recorded in the
  ledger as one readable block each.

## [0.1.0] - 2026-06-17

### Added
- Org-first AI prompting with `@handle` context references, pinned context, and codemap-backed project slices.
- gptel-backed model and preset selection, including provider onboarding for OAuth and API-key flows.
- Companion buffers and structured response blocks for working on prompts outside Org source trees.
- Inline edit review flows with diff rendering and accept/reject mechanics for generated code changes.
- Codemap generation and project exploration helpers for navigating larger codebases from inside Emacs.
- Armory views for agents, conversations, jobs, and related operational state.
- A modularized codebase split into focused façade-backed modules instead of a single monolithic entry file.

[Unreleased]: https://github.com/ryjm/ogent/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/ryjm/ogent/releases/tag/v0.1.0
