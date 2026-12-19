# FlowDown Agent Guide

## Workflow

- Drive builds, tests, and checks via `Makefile` (`make help`, `make lint`, `make test`); never invoke `xcodebuild` directly—add a target first.
- `FlowDown.xcscheme` runs `git submodule update` before builds/tests; stage or commit intended gitlink changes first or they revert from the index.
- Catalyst entitlement changes and Xcode upgrades are signing-profile migrations: keep the notarization profile in sync.

## UI Rendering

- Coalesce drags and live resizes onto a `CADisplayLink` before animated layout; per-event animation outruns run-loop commits and freezes the window.
- Replies >4,096 pt draw in tiles (`ChatMarkdownView.tiledDrawing`). Render images via `CALayer.render(in:)`, not `snapshotView(afterScreenUpdates:)` (near-screen tiles only; blank at ≥8,192 pixel rows). Layout moves must call `setNeedsLayout()` on the label (`AiMessageView.updateTilesAfterListLayout()`).
- Never rebuild `UIScrollEdgeEffect` or attach private `variableBlur` to a `UIVisualEffectView` backdrop (UIKit re-asserts material filters into a hard-clipped uniform blur). `variableBlur` masks work only on an owned `CABackdropLayer`; iOS 26+ uses `UIGlassContainerEffect`.

## Model Integration & Tools

- Derive MLX tool parsers from the checkpoint chat-template protocol (not architecture alone, e.g. FunctionGemma) and carry overrides through directory loading; keep source order, finalize EOS-delimited parsers, and never leak protocol payloads as text.
- Foundation Models partials are cumulative text plus at most one tool call: emit text deltas only, then treat the tool event as terminal for the next turn.
- Local reasoning uses `reasoningConfig`, seeds routing from the prepared prompt (prefilled opening delimiter), and preserves split delimiters across chunks.
- Resolve calls against the request-time `ModelToolSet` snapshot. `.privateData`/`.external`/`.code` (`flowdown_script`) tools wait on `ModelToolApprovalGate` under Require Confirmation; `.code` never runs headless; web tools run at once. Unknown names, denials, and failures return as tool results; only cancellation ends the turn.
- Structured-output contract changes must migrate replay fixtures in the same change (route by most specific semantic discriminator first) and pass `make test-online-e2e`.

## Localization

- Product name is `浮望` (no spaces around it) in `zh-Hans`/`zh-Hant` and `FlowDown` elsewhere (incl. App Store copy); never change it without owner approval, and ask if ambiguous.
- Add keys via `Resources/DevKit/scripts/update_missing_i18n.py` (`NEW_STRINGS`) instead of hand-editing `.xcstrings`.
- Overload trap: APIs accepting both `String` and `String.LocalizationValue` pick `String` for literals, turning interpolated text into the lookup key and shipping English—wrap in `String(localized:)`.

## Menus

- Route all context menus, bar/button menus, swipe actions, drag-and-drop proposals, Mac menu bar commands, and VoiceOver custom actions through `FlowDown/Backend/Menus/` (`MenuSubject`, `MenuCatalogue`, `MenuPlanner`, `MenuRenderer`, `MenuHost`, `MenuHost+Conversations`, `MenuHost+Messages`, `MenuHost+Settings`, `MenuHost+Drag`, `DeferredButtonMenuHost`, `MenuDragDrop`, `MenuCommands`, `UIBarButtonItem+Duo`). Conversation surfaces share `MenuHost.makeConversationHost(...)`; message, attachment, trace search, and input surfaces share `MenuHost+Messages` and `MenuHost.attachDeferredButtonMenu`; settings, models, chat templates, MCP tools, logs, evaluation, `ConfigurableView`, `CodeEditorController`, and `TranslationProviderView` share `MenuHost+Settings`, `MenuHost.barButtonItem(...)`, and `DeferredButtonMenuHost`.
- Mac menu bar and hardware keyboard commands live in `MenuCommands` (`MenuCommands.buildMainMenu`, `MenuCommands.validate`/`applyValidation`, `MenuCommands.sidebarOrderedIdentifiers`, `MenuCommandsRebuildObserver`) with `AppDelegate+Menu.swift` as a thin `UIResponder` bridge. All destructive menu bar commands (including non-empty `⌘⇧⌫` deletion) confirm through `MenuHost`, modal presentations disable background conversation/navigation shortcuts, failed-migration read-only conversations disable mutating commands, and bare/text-yielding shortcuts yield while a text input (`UITextField`/`UITextView`/`UITextInput`/Runestone) is first responder.
- Hard invariants: max submenu depth ≤ 1; destructive actions always sit alone in the final section and confirm before executing (exempting only empty-conversation deletion and custom icon removal); destructive swipe configurations must set `performsFirstActionWithFullSwipe = false`; always use `UIDeferredMenuElement.uncached`; never issue network requests during menu construction (Mac Catalyst `#221`/`#243`).
- Build list/card targeted previews through `MenuPreview` (verifies `view.window != nil`); keep PR `#505`/`#506` solid message preview cards in `MessageContextMenuPreview.swift` / `MessageListRowView.swift`. Present alerts/sheets via `presentOnTop(_:animated:completion:)`, and construct navigation bar buttons via `UIBarButtonItem.duoItem(...)` / `MenuHost.barButtonItem(...)` (`UIBarButtonItem+Duo.swift`, guarding iOS 27.1 `visibilityPriority` with `#if FLOWDOWN_HAS_RESERVED_REGIONS && !targetEnvironment(macCatalyst)`): primary Done/Cancel/Close/Start/Back buttons use `.high`, add/import/share/refresh use `.standard`, and secondary overflow (`...`), filter (`line.3.horizontal.decrease`), and clear-all controls use `.low`. Never alter `FadeBarNavigationController` or `FloatingChrome` appearance or introduce circle-in-circle Liquid Glass toolbar icons.
- Steady-state exact-count allowlists in `Resources/DevKit/scripts/check_repo_invariants.py` (`menu_unification_guards`) allow ONLY the permanent `MessageListRowView.swift` (1/3) and `FadeBarNavigationController.swift` (2) hosts; keep all other counts at 0 and pass `make lint`.
