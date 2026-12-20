# Knopo — Specification

A local-first, single-user outliner: everything is a block, pages are trees of blocks, knowledge is connected through `[[Page]]` references and block references, and a daily journal is the default entry point.

This document specifies functional behavior, the data model, the on-disk format, and the chosen technology stack (§15). Knopo is a native macOS application.

---

## 1. Goals and non-goals

### Goals

- Outline editor where every piece of content is a **block** in a tree.
- Plain **Markdown files** on disk as the source of truth; the app must never hold data hostage.
- **Page references** (`[[Page]]`), **block references** (`((block-id))`), and a **linked-references** panel.
- **Tags** as lightweight labels (`#tag`) — a separate namespace from pages.
- **Journal**: one page per day, auto-created, reverse-chronologically browsable.
- **Favourites** and **recent pages** for navigation.
- **Queries** for tags, page references, task state, and properties (§17).
- Fast full-graph operations (backlinks, search) on graphs up to ~10,000 pages / ~1,000,000 blocks.

### Non-goals

- Whiteboards, flashcards, PDF annotation, task management beyond plain text.
- Plugin system, themes beyond light/dark, custom CSS.
- HTTP server, sync service, real-time collaboration, multi-user anything.
- Mobile apps and cross-platform support. Native macOS only.
- WYSIWYG rich-text editing. Blocks are edited as Markdown source with live preview when not focused (see §5.4).

---

## 2. Core concepts

| Concept | Definition |
|---|---|
| **Graph** | A directory on disk containing all pages of one knowledge base. |
| **Page** | A named document consisting of an ordered tree of blocks. Maps 1:1 to a Markdown file. |
| **Block** | A single outline node: one Markdown paragraph plus its children. The atomic unit of editing, referencing, and folding. |
| **Journal page** | A page whose name is a date; created automatically. |
| **Page reference** | An inline link `[[Page Name]]` from a block to a page. |
| **Block reference** | An inline transclusion `((block-id))` of one block into another location. |
| **Tag** | An inline label `#tag`. Not a page; has no content of its own. |
| **Linked references** | The list of blocks elsewhere in the graph that reference the current page, shown below the page content. |

---

## 3. Data model

### 3.1 Block

```
Block {
  id:        UUIDv4            // stable for the block's lifetime
  content:   string            // raw Markdown source, single logical paragraph
  children:  Block[]           // ordered
  collapsed: bool              // fold state (persisted)
}
```

Derived (indexed, not stored): the set of page references, block references, and tags parsed out of `content`.

Rules:

- A block's `id` is assigned at creation and never changes, including across moves between pages. This is what makes block references durable.
- `content` may be empty (placeholder blocks are allowed).
- Block order within a parent is significant and user-controlled.

### 3.2 Page

```
Page {
  name:      string            // unique, case-insensitive; display case = case at creation
  blocks:    Block[]           // top-level blocks
  isJournal: bool              // derived from name/location
  properties: map<string, string>   // optional page-level key:: value pairs (front block)
}
```

Rules:

- Page names are unique **case-insensitively**: `[[Project X]]` and `[[project x]]` resolve to the same page. Matching is a **locale-independent** Unicode lowercasing, so a Turkish locale cannot fold `I` to `ı` and split `[[Istanbul]]` across two files. It is not full case folding: `Straße` and `STRASSE` stay two pages. The display name uses the casing from when the page was first created; renaming can change it.
- Forbidden characters in page names: `/ \ # [ ]` and leading/trailing whitespace. `/` is reserved for hierarchy (see below).
- **Namespaces**: a `/` in a page name (`[[Projects/Outliner]]`) creates a flat page whose name contains the separator. The page browser groups such pages hierarchically for display, but there is no inheritance or other semantics.
- A page exists if (a) its file exists, or (b) it is referenced from somewhere. Case (b) is a **stub page**: it has no file until the user adds content to it. Linked references still work on stubs.

### 3.3 Tag

A tag is nothing but a normalized string. The system maintains a derived index:

```
TagIndex: map<tag-name, Set<block-id>>
```

There is no tag entity to open as a document, no tag content, no tag properties. See §8.

---

## 4. On-disk format

### 4.1 Layout

```
<graph-root>/
  pages/
    Project X.md
    Projects%2FOutliner.md        // '/' percent-encoded in filenames
  journals/
    2026-06-10.md
  assets/                          // images and PDFs; created on demand
  .knopo/
    config.json                   // favourites, settings
    cache.db                      // rebuildable index (SQLite); safe to delete
    cache.db-wal, cache.db-shm    // SQLite WAL companions to the above
```

- One page = one file. Filename = actual page name with filesystem-unsafe characters percent-encoded. The optional `title::` heading override does not determine the filename.
- Relative image sources (`![alt](src)`) resolve against `assets/`. Knopo *emits* the `../assets/<file>` form — relative to the page file, which is how Logseq, GitHub, and Obsidian resolve it — so pages stay portable; both forms are read. Imported filenames replace spaces with `_` (CommonMark forbids spaces in a link destination); name collisions use readable `-1`, `-2`, … suffixes; deleting a block does not delete its asset (there is no asset garbage collection in v1).
- `cache.db` holds the block/reference/tag index and recent-pages list. It is a **cache**: deleting it loses nothing except recents; the app rebuilds it from the Markdown files on next start — delete its `-wal`/`-shm` companions along with it.
- The index is opened in **WAL** mode, so a reference lookup or search never waits for the debounced reindex of the page you are typing in. WAL needs a shared-memory file that network filesystems (SMB, NFS) do not provide; on one, the index falls back to a single serialized connection, where a read can wait out a running write. Graphs stay openable either way, and note files are unaffected — they are written directly, not through SQLite.
- `config.json` holds favourites and per-graph settings. It is authoritative (not rebuildable) and should be committed/backed up along with pages. App-wide appearance preferences live in `UserDefaults` instead.

### 4.2 File format

Pages are serialized as Markdown bullet lists; indentation (2 spaces) encodes the tree.

```markdown
- First top-level block
  - A child block
    id:: 6f1c9e2a-3b4d-4c5e-8f90-1a2b3c4d5e6f
  - Another child, **bold** and a link to [[Project X]] #urgent
- Second top-level block ((6f1c9e2a-3b4d-4c5e-8f90-1a2b3c4d5e6f))
```

Rules:

- Each bullet (`- `) is one block. Continuation lines indented to the bullet's content column belong to the same block (multi-line blocks: code fences, quotes).
- A closed, unindented fenced example after a bullet keeps its headings and bullets inside the example. A sibling bullet can end an unfinished indented fence.
- **Dash-less headings** — an unindented `# Heading` through `###### Heading` also starts an editable top-level block, including before the first bullet. Heading level does not change outline depth. Following text and block properties belong to that heading; indented bullets are its children. Only the first paragraph uses heading styling; continuation text uses the body font. Headings inside fenced code or indented continuation text do not start blocks. Unedited headings retain their exact source, including the missing dash; edited headings serialize as ordinary `- # Heading` blocks.
- **Preamble** — page properties and other text before the first outline block are preserved verbatim. Page properties can be edited separately; other preamble text is displayed read-only above the outline.
- `id:: <uuid>` is written as a property line under a block **only when the block is referenced** by at least one block reference. Unreferenced blocks carry no persisted id (their UUIDs live only in the cache), keeping files clean. Once written, an `id::` is never removed automatically.
- `collapsed:: true` is persisted the same way, only when true.
- Numbered items use `knopo.list-type:: ordered` on each item. Existing `logseq.order-list-type:: number` items are also numbered and keep their key through edits and saves. Either recognized value enables numbering; unknown values remain stored and do not mask the other key. New items always use the Knopo key. Removing numbering clears both keys. Explicitly writing a Knopo value other than `ordered` also removes the Logseq key. Both keys are hidden presentation properties: preserved in files, omitted from focused source and rendered property text. Preamble properties do not number blocks.
- First-block properties (`key:: value` lines) are parsed, displayed, and round-tripped; `title::` supplies an optional page-heading override and `alias::` supplies alternative page names (§6.3). Preamble `tags::` properties carry page-scoped tags (§8.2). `key:: value` lines written un-bulleted in the preamble (the Logseq page-property convention) are also indexed as page properties — stored page-scoped, kept distinct from block properties — so `{{query key:: value}}` surfaces the page as a page-level result (even a properties-only page with no blocks), without conflating page and block properties. The heading override reads the first preamble `title` when nonblank, then falls back to the first block's `title`. It applies to the opened page's heading, page breadcrumb, and window/tab title. In the right sidebar, both the page card header and the page breadcrumb use it. References, page lists, sidebar navigation labels, and the journal feed retain their name/date labels. `title::` does not supply a linkable name or a page-search/completion candidate; actual names and explicit aliases do. Editing a title preserves page identity, filename, and incoming references.
- **Page metadata edits inline.** Click a property label or value to edit its `key:: value` source in place. Property names align with the page title and values share a column. In narrow panes each value sits below its name. Page tags use the same style as block tags with extra space inside and between chips. Clicking a chip opens the tag view. Clicking the label or surrounding space starts editing. A pencil appears on hover or keyboard focus. Typing a single `key:: value` line in an initially empty first block and pressing Enter creates page metadata and starts the next property line, including in the journal feed. Enter in existing metadata commits the row and inserts a new property draft immediately after it. An empty property editor shows the placeholder `property:: value` until typing begins. Enter on a blank metadata line moves to the first outline block. A click outside commits without inserting a row; Tab and Shift+Tab move between properties; Escape dismisses completion before ending the edit. Properties beneath ordinary block content remain attached to that block. **Add Page Property** in the page or sidebar-card menu is an optional shortcut to an inline draft, and a property’s context menu can remove it. There is no separate form or permanent edit-button row. Each completed edit is undoable. Properties remain un-bulleted and page-scoped, untouched lines retain their source, and fenced examples are ignored. Invalid or conflicting drafts remain editable; drafts survive navigation within the running app. A conflict offers Reload Property before committing.
- Files edited externally are detected via file-watcher and reloaded; if the page is open with unsaved changes, last-writer-wins with the losing version saved to `.knopo/conflicts/`.
- The app must **round-trip** files byte-stably: opening and saving a page without edits must not change the file.
- Untouched blocks retain their original source bytes, including line endings. Edited blocks and blocks moved to a different depth serialize canonically with LF line endings. Editing a CRLF file can therefore leave it with mixed line endings.

---

## 5. Markdown support

### 5.1 Inline syntax (rendered within a block)

| Syntax | Rendering |
|---|---|
| `**bold**`, `__bold__`, `*italic*`, `_italic_`, `~~strike~~` | as usual |
| `` `code` `` | inline code. Matching runs of backticks enclose literal shorter or longer runs on the same line. A space just inside each delimiter is removed when the span contains non-space text |
| `==highlight==` | highlighted text |
| `[label](url)` | external link — underlined and marked with a trailing ↗ to distinguish it from internal references; opens in system browser |
| `https://…` (bare) | a bare `http(s)://` URL (no `[…](…)`) autolinks: shown as itself, underlined and clickable, opens in the system browser. Recognized at a word boundary; trailing sentence punctuation and an unbalanced `)` are excluded. No ↗ (the URL is self-evidently external). The source text is unchanged (round-trips) |
| `<https://example.com>`, `<name@example.com>` | An angle-bracketed URI or email address displays as a link without brackets. An email address opens a mailto link. Punctuation inside the brackets belongs to the destination |
| `![alt](path-or-url)` | inline image; relative paths resolve against `<graph-root>/assets/`. Display sizes accept Obsidian's `![alt\|W](src)` / `![alt\|WxH](src)` and Logseq's `![alt](src){:height H, :width W}` suffix (either dimension may appear alone). Knopo emits the pipe form when resizing |
| `[[Page Name]]` | page reference (§6), rendered in the system link color. The target is the literal name in the file, resolved through page-name and alias rules. The label retains the written name or alias; journal date references use the configured date format — `[[2026-06-10]]` can show as "Jun 10, 2026". A `title::` heading override does not replace reference labels. Faint `[[ ]]` brackets around the name are an optional per-app viewing preference (off by default), not stored in the file |
| `((uuid))` | block reference (§7) |
| `#tag`, `#[[multi word tag]]` | tag chip (§8) |
| `$...$` | inline math (KaTeX-compatible subset) |
| `\` + special char | backslash escape: the next character loses its special inline meaning and renders literally, dropping the backslash. Covers the token openers (`#` `[` `(` `{` `<`) and the formatting markers (`` ` `` `*` `_` `~` `=` `$`) — so `\#tag` is plain text and `\$5` is a dollar amount, not math. Also suppresses autocomplete at the escaped trigger. A `\` before any other character stays literal, so `\\` and paths like `C:\Users` are untouched |

Matching underscores at word boundaries give `_italic_`, `__bold__`, or `___bold italic___`. Underscores within words stay literal in names such as `snake_case_name`. Escape a delimiter with `\_` to display it.

### 5.2 Block-level syntax

A block whose content starts with a recognized prefix renders accordingly:

| Prefix | Rendering |
|---|---|
| `# ` … `###### ` | heading (heading level is visual only; outline depth is independent) |
| `> ` | block quote |
| `#+BEGIN_QUOTE` … `#+END_QUOTE` | block quote (org-mode container form; render-only, recognized for compatibility — the markers round-trip untouched) |
| ```` ``` ```` fenced code | code block (the whole fence is one block). Backtick and tilde fences use three or more of the same character. A closing line uses the same character at least as many times, with only optional surrounding whitespace. Inside a focused fence, `Enter` inserts a newline and `Tab` inserts an indent, instead of acting on the outline. No per-language syntax highlighting in v1 — the language tag is stored and shown, code renders monospace |
| `\|` first line + delimiter row | GFM pipe table (the whole table is one block) — see below |
| `---`, `***`, `___` | horizontal rule. Use three or more of the same marker on one line, optionally separated or surrounded by spaces or tabs |
| `TODO` / `DONE` / `CANCELLED` | A leading task keyword, alone or followed by a space, displays as an empty box, a checkmark, or an ×. Completed and cancelled tasks use subdued text. Choose **Cancel Task** from a TODO block’s context menu to cancel it in one undo step. Clicking the checkbox completes an open task or reopens a closed one. |
| `[ ]` / `[x]` / `[X]` | Markdown task. Click or press Cmd+Enter to toggle between `[ ]` and `[x]`. These tasks appear in TODO and DONE queries. Cancel Task writes `CANCELLED` |

**Tables** (GitHub-style pipe tables) are one block, like a fence. A first line starting with `|` followed by a delimiter row (`| --- | :---: | ---: |`) of the same cell count makes the block a table — without that delimiter, pipe-shaped lines stay plain text, so a `|` in prose is safe. Cells hold ordinary inline Markdown (page refs, tags, emphasis, code all render, and refs in cells are indexed like any others); `\|` is a literal pipe and a `|` inside a code span doesn't split a cell. The delimiter row sets each column's alignment (left / center / right), and rows are padded or truncated to the header's width so the grid stays rectangular.

A focused table shows its raw source — there is no cell-level editing UX in v1 (no Tab-between-cells, no `/table`). Inside a table `Enter` adds a row; pressing it again on the blank row that opens leaves the table and splits the block, dropping that blank row. Pasting multi-line text into a table — or pasting table-shaped text anywhere — keeps it in the one block instead of splitting it into blocks by line.

**Table width** is set per table by a `table-width::` block property. It is an *edit-only* property: typed and edited as text in the focused block's source, but not part of the rendered body — it describes the layout, so showing it next to the result would be noise. (Contrast `background-color::` in §5.6, which is hidden from the editor too and set from the bullet menu.)

| Value | Layout |
|---|---|
| `max` (default) | as wide as the row allows: columns share the full content width in proportion to their natural widths |
| `min` | only as wide as its content needs |

**A table never exceeds the row either way** — it is fitted, not clipped. When the natural columns don't fit, the widest ones shrink until the table fits. Narrow columns keep their width, so a `Qty` column stays legible. A table with more columns than the row can seat trims its cell padding rather than overflow. Widths are recomputed as the window resizes.

v1 limitation: a cell never wraps — an over-long one tail-truncates with an ellipsis at whatever width its column gets. Where there is no room to lay a grid out — reference and query-result rows and hover previews — a table block shows its raw pipe source instead. Tables inside `{{embed}}` transclusions use the available width inside the generated region. Conversely, an `{{embed}}` or `{{query}}` *inside a cell* renders as the muted chip it does elsewhere, never as an expanded region: a cell is one line, and a multi-row result set has nowhere to go in it.

**Numbered outline items** use consecutive sibling runs. Each run starts at 1; an ordinary sibling ends it. Descendants do not advance the parent's counter. Consecutive numbered ancestors cycle the marker style through decimal (`1.`), lowercase alphabetic (`a.` through `z.`, `aa.`, …), and lowercase Roman (`i.`, `ii.`, …), then repeat. A bulleted ancestor breaks the style chain. Roman ordinals above 3999 use decimal labels. Each item opts in independently, and empty numbered items keep a visible marker. TODO checkboxes and headings retain their body rendering.

Labels come from the full source tree, so folding, zoom, embeds, queries, Linked References, tag results, and hover previews retain the source ordinal and style. Inline block references remain content-only. Numbered hosts containing only an embed or query keep their own marker on a first line, with generated content starting below it. All rows reserve a stable marker slot that fits `88.`, including ordinary rows with no numbered siblings. Ordinary bullets align with the digit in `1.`; numbers remain right-aligned with punctuation to the right. Mixed rows share a content column at the minimum width. Wider labels expand only their consecutive numbered run and its descendants. Indenting, outdenting, or toggling numbering must not move unrelated rows. Marker clicks zoom, drags move, and right-clicks open the block menu.

### 5.3 Explicitly unsupported

- Setext headings, HTML passthrough (HTML is escaped and shown literally), footnotes, arbitrary Markdown lists within a block body. A stored body starting with `1.` remains literal; numbered outline items use properties (§4.2).

### 5.4 Editing model

- The focused block shows **raw Markdown source** in a plain text editor.
- Unfocused blocks show the **rendered** form.
- `Enter` creates a sibling block below; `Shift+Enter` inserts a newline inside the block; `Tab` / `Shift+Tab` indent/outdent; `Backspace` at start of an empty block deletes it and focuses the previous block. With a multi-block selection, `Tab` indents the whole run under the block above it and `Shift+Tab` lifts it one level (contiguous siblings only; a run outdents as a plain group-lift, without the single block's trailing-sibling adoption).
- `Alt+↑/↓` moves a block (with subtree) among its siblings. With a multi-block selection, the selected blocks move as one unit: a selected descendant travels with its selected ancestor, and the top-most selected blocks must be contiguous siblings (otherwise nothing moves).
- `Cmd+Enter` makes a plain block a `TODO`, completes a `TODO`, or reopens a `DONE` or `CANCELLED` task (§5.2).
- **The caret stays on screen.** Any move that could take it past the edge — arrowing between blocks, `Enter`, typing that wraps a new line — scrolls the outline just far enough to bring it back, with a line of margin below it. (Each block is its own one-block-tall editor, so the text system's own caret scrolling has nothing to scroll.)
- Typing a formatting marker over a **selection** wraps it instead of replacing it: `[`, `` ` ``, `*`, `_`, `~`, `=`, `$` surround the selected text, which stays selected — pressing the key again doubles the marker (`[` `[` → `[[Page]]`, `*` `*` → `**bold**`).
- Clicking a bullet **zooms** into that block: it becomes the temporary page root, shown as the first row with its children below (even when collapsed), and a breadcrumb of its ancestors leads back. Edits stay inside the zoomed block: the root cannot be moved or deleted (deleting a selection that includes it removes only the other blocks), blocks cannot be moved out of it, and `Enter` or a paste in the root adds its first children. A paste into an empty root fills the root itself first, with the first block's text and properties. A cut that includes the root leaves the root off the clipboard. Clicking the fold triangle toggles `collapsed`. An ordinary empty leaf block hides its bullet while unfocused (the gutter is kept, so nothing shifts) — except when it is the page's only block, where hiding it would leave the page showing nothing at all.
- **Opening a page can put the caret where you'd write.** Today's journal is a writing surface, so presenting it focuses an empty block at the end — appending one when the day already has content, and reusing the one that's already there otherwise (so revisiting never stacks blank blocks). Past journal days and ordinary pages don't: they open quiet, except when there is nothing to read at all — a single empty block, which is what a page you have only linked to looks like. Appending is an in-memory change with no save scheduled, so *visiting* the journal can never dirty its file; the block reaches disk when you type in it (§10). The block is also **scrolled into view** — on a day taller than the window the caret would otherwise be below the fold, making the whole thing look like it had done nothing.
- **A blank block draws a hint** while it is the outline's only row *and focused*: "Start typing, or / for commands" (§5.5). Only while focused — a hint in a block you are not editing reads as the page's content, the more so because an empty leaf hides its bullet. Unfocused, that block shows its bullet instead (§5.2), which says "a block lives here" without pretending to be text. It is drawn, not inserted — never part of the block's text, so never saved, indexed, or matched by find. A trailing block on a day that already has content gets a caret and no hint; so does an empty block created mid-outline. Right-sidebar panes never take focus this way — they are for reference. The converse does apply: a main outline opening ready to write takes focus *from* a pane that was being edited (the pane ends its own editing, committing what was typed), because a pane is a reference card while the main view is where you work. It never takes focus from another main outline — a journal-feed sibling, or the day the rollover just added while you were typing in another.
- **An outline with no blocks at all** — a page whose file has been emptied, or a preamble-only file — is given one, so every empty outline looks the same rather than having a second, click-to-create affordance of its own. As above the block is created in memory, so navigating never writes to the file.
- **Dragging a bullet** moves the block (with subtree): dropping between rows inserts it as the sibling before the row below the gap; dropping onto a row inserts it as that block's first child (expanding it if collapsed). Dragging a bullet inside the node selection moves the whole selection; drops into a dragged subtree are rejected. Blocks keep their ids across drops, so block references stay intact. Same-page only for now.
- **Dragging image or PDF files from Finder** copies them into `assets/` and inserts one `![name](../assets/file)` block per file using the same drop geometry as bullet drags; dropping onto a collapsed block expands it. Images are limited to **64 MB** per file and PDFs to **512 MB** (1 MB = 1,000,000 bytes; the limit itself is allowed). Symlinks are resolved and their target bytes copied into the graph. File size is checked before reading or copying; existing regular files in `assets/` are reused without applying the import limit. Failed imports are listed in one alert; valid files in the same drop still import in order. Hovering any drag over a collapsed block for a moment **spring-loads** it open (like Finder folders), so the drop can target the blocks inside. Pasting copied image or PDF files imports them with the same limits and inserts their Markdown at the caret. Pasting bitmap data does the same only when the clipboard has no text, so text remains the preferred paste representation. The image limit also applies to pasted image files, encoded PNG bitmap data, and `/image` imports.
- **Resizing images**: hovering an image shows a width handle on its right edge. Dragging it horizontally changes the width while preserving the image's natural aspect ratio (with a dashed outline and size badge during the drag), then rewrites the token as `![alt|W](src)` in one undo step. Resizing a Logseq-sized image converts its `{…}` suffix to the pipe form.
- **Opening an image's file**: a click on an image edits its block like any other click, so the file is reached from the block context menu. Right-clicking an image adds **Quick Look**, **Open in Default App** and **Reveal in Finder** above the usual items, including for an image inside an embed. A PDF source renders its first page as the image; Quick Look shows every page. With blocks selected, `Space` opens Quick Look on their images and PDFs, in outline order and each file once. The arrow keys step through them and `Space` again closes the panel, as in Finder. Children and embeds are not included.

**Numbered-list editing.** The block menu's checkable **Numbered List** action toggles the current item. In node selection it targets only the top-most selected blocks: remove numbering if all are numbered, otherwise enable it on all. The action is one undo step and keeps the caret or selection. `/numbered-list` enables numbering. Directly typing exactly `1. ` at the start of an empty ordinary block enables numbering and removes that prefix; paste and composition do not trigger it. Undo restores the literal command or prefix.

Enter-created siblings match the current item's numbered state, including a blank sibling inserted above at offset zero. First children of expanded parents or zoom roots match the first existing child's state, or start ordinary when there are no children. Newly authored numbered items use the Knopo key even in imported runs. Tab, moves, drags, and structural undo keep existing numbering properties. Backspace at a numbered item's start clears numbering first. A forward merge keeps the receiver's format; numbering alone on the consumed item does not prevent it, while user properties retain their existing merge protections.

Enter on an empty numbered leaf outdents it when its immediate parent is numbered and the result stays in zoom scope. Following siblings become its children in order. Otherwise Enter clears numbering in place, preserving other metadata. Empty means the focused source is empty: visible or explicitly typed property lines prevent this exit. Shift Enter remains an in-block newline.

Typing either numbering property explicitly applies its current value immediately outside fences, replacing any prior value for that key. The line and caret remain in the active editor until the next editing session, when the property is hidden. Provisional values derive from the session's original numbering properties and the property lines still visible outside fences. Deleting a line, breaking its property syntax, or putting it inside a fence restores the original value, including a Logseq key provisionally removed by a non-`ordered` Knopo value. Formatting commands commit provisional changes and establish a new snapshot; undo/redo restores the matching source buffer and snapshot. All property-looking lines inside fenced code remain content.

### 5.5 Slash commands

Typing `/` at a word start in the focused block opens the command popup — the same hand-rolled panel as the `[[` / `((` / `#` autocompletes: continued typing filters by command-name prefix, `↑`/`↓` navigate, `Enter`/`Tab` commit, `Esc` dismisses. Committing always **removes the typed trigger** (the `/` and any filter text) before applying the command's edit. While the popup is open, `Enter` commits the popup and never splits the block.

Commands share an undo step with their typed trigger (§13), except `/numbered-list`, whose separate formatting step restores the typed command on undo.

| Command | Effect |
|---|---|
| `/today`, `/tomorrow`, `/yesterday` | inserts the corresponding `[[<ISO date>]]` reference (§10) |
| `/date` | opens a calendar to insert `[[<ISO date>]]` for any chosen day (§5.5.4) |
| `/numbered-list` | enables numbering on the current block and removes the command as one undo step |
| `/quote` | prefixes the block with `> ` (block-level quote, §5.2); no-op if the prefix is already present |
| `/code-block` | inserts a fenced code block skeleton (§5.5.1) |
| `/link` | inserts a Markdown link skeleton (§5.5.2) |
| `/image` | opens an image picker and inserts image Markdown (§5.5.5) |
| `/page-embed`, `/block-embed` | inserts a `{{embed [[…]]}}` / `{{embed ((…))}}` skeleton and opens the page / block picker inside it (§5.5.3, §7.6) |
| `/query` | inserts a `{{query …}}` skeleton with the caret inside, ready to type a filter (§17) |

#### 5.5.1 `/code-block`

- Committing inserts, at the trigger position:

  ~~~
  ```
  ⟨empty line⟩
  ```
  ~~~

  i.e. the literal text `` ```\n\n``` ``, and places the caret **at the end of the opening fence line**, so typing a language tag (`` ```swift ``) is immediate and optional.
- The skeleton renders as a syntax-highlighted code block (§5.2) when the fence starts the block — the normal case, since `/` commands trigger at word starts and code blocks are typically created in empty blocks. If the trigger was mid-text, the fence is inserted verbatim at the caret and renders literally; the command does not try to rearrange surrounding content.
- **Enter inside a fence**: when the focused block's content starts with an opening fence and the caret is on or before the closing fence line, `Enter` inserts a newline (as `Shift+Enter` does) instead of splitting the block — a code block is one block (§5.2), and splitting mid-fence would corrupt it. With the caret after the closing fence line, `Enter` splits as usual.
- No language autocomplete in v1; the language tag is free text.

#### 5.5.2 `/link`

- Committing the command removes the trigger text and opens a small **link panel** anchored at the caret (popover-style, like the autocomplete panel — not a window-modal sheet), with two fields:
  - **Label** — initial keyboard focus.
  - **URL** — pre-filled when the clipboard holds a single plausible URL (one line, scheme `http`/`https`/`file`); otherwise empty.
- Keyboard flow: `Tab` moves between fields, `Enter` in either field confirms, `Esc` cancels. Clicking outside the panel cancels.
- On confirm, `[label](url)` is inserted at the trigger position and the caret lands after the closing `)`. If the label is empty, the URL doubles as the label (`[https://…](https://…)`).
- Confirm is disabled while the URL field is empty; no further validation — a malformed URL is the user's to own and renders per §5.1 (external link opening in the system browser).
- On cancel, nothing is inserted (the trigger was consumed when the command was chosen).

#### 5.5.3 `/page-embed`, `/block-embed`

- Both appear under the prefix `embed` as well as their own names, so typing `/embed` lists both.
- Committing replaces the trigger with a skeleton — `{{embed [[]]}}` (page) or `{{embed (())}}` (block) — and drops the caret between the inner brackets, which immediately re-opens the matching picker (the page autocomplete §6.1, or the block search §7.1) so the target is chosen inline.
- Choosing a target inserts `[[Name]]` / `((uuid))` between the inner brackets, **absorbing** the skeleton's pre-supplied closing `]]` / `))` so the result is exactly `{{embed [[Name]]}}` / `{{embed ((uuid))}}` (never a doubled close). Pasting a complete `[[Name]]` / `((uuid))` into the matching skeleton does the same. A chosen block target, or a pasted one that resolves in the graph, persists `id::` on its source block as with any `((ref))` (§7.1).
- Dismissing the inner picker (`Esc`) leaves the skeleton in place as ordinary, editable text; an incomplete `{{embed [[]]}}` is not a valid embed and renders literally until completed (§7.6).

#### 5.5.4 `/date`

- Committing the command removes the trigger and opens a small **date picker** anchored at the caret (a graphical month calendar, popover-style like `/link` — not a window-modal sheet), preselecting today.
- Click a day to select it; `Enter` (or the Insert button) confirms, `Esc` (or clicking outside) cancels. Double-clicking a day confirms immediately.
- On confirm, `[[<ISO date>]]` for the chosen day is inserted at the trigger position (the same stable ISO form `/today` uses, §10), so it renders as the pretty date title and links to that journal page. On cancel, nothing is inserted.
- Free-form natural-language date entry ("next friday") remains deferred.

#### 5.5.5 `/image`

- Committing the command removes the trigger and opens a window-modal file sheet restricted to images. Multiple files may be selected.
- Confirming copies the selected files into `assets/` and inserts their Markdown at the trigger position. Cancel inserts nothing; in both cases focus and the caret return to the edited block.

Acceptance criteria for §5.5.1–5.5.5:

1. In an empty block, `/code-block` + `Enter` yields a block whose content is `` ```\n\n``` `` with the caret after the opening backticks; typing `swift`, `Enter`, `let x = 1` produces a rendered Swift code block when focus leaves.
2. `Enter` with the caret inside the fence inserts newlines; `Enter` after the closing fence creates a sibling block.
3. `/link` opens the panel with focus in Label; with `https://example.org` on the clipboard the URL field is pre-filled. Label "docs" + Enter inserts `[docs](https://example.org)` with the caret after `)`. Empty label inserts the URL as label. Esc inserts nothing.
4. `/block-embed` + selecting a block via the inner search yields exactly `{{embed ((<uuid>))}}` (no doubled `))`), which renders as a read-only transclusion of that block's subtree (§7.6); `/page-embed` + selecting "Foo" yields `{{embed [[Foo]]}}`.
5. `/date` opens the calendar; picking June 10 2026 inserts `[[2026-06-10]]` (rendering as "Jun 10th, 2026"); `Esc` inserts nothing.
6. `/image` opens an image-only multi-select sheet; confirming inserts each selected image at the trigger position, while cancelling inserts nothing and restores editor focus.
7. All commands replace the typed trigger text exactly (no stray `/`) and round-trip byte-stably like any block content (§4.2). They share an undo step with their typed trigger, except `/numbered-list`, whose formatting step restores the typed command on undo.

### 5.6 Block background colors

A block can carry a background color, rendered as a soft rounded box behind its content.

- **Setting.** Right-click the block's bullet → **Background Color** → pick a preset, or **None** to clear. The current color is checkmarked.
- **Palette.** A fixed set of named colors — gray, red, orange, yellow, green, blue, purple, pink — each appearance-aware (soft pastel in light, muted in dark). Names, not hex, so the tint adapts and stays portable.
- **Storage.** A *hidden* block property `background-color:: <name>`. Like `id::` / `collapsed::` (§4.2), it round-trips in the file but is never shown as editable property text or rendered as a `key: value` line — only its effect (the colored box) appears. Unknown values render no box.
- **Scope.** v1 tints the block's own content area; it does not extend the color over the block's children.

---

## 6. Page references — `[[Page]]`

### 6.1 Syntax and behavior

- Typing `[[` opens an autocomplete popup listing pages by fuzzy match on name, ranked by match closeness (exact → prefix → substring → loose subsequence) then recency of access. An option to create a page with the typed text appears when it is a valid name that does not already identify a page, alias, or referenced stub. Cmd+K follows the same rule; existing stubs open directly and get a file when content is added.
- A committed reference is stored literally as `[[Page Name]]` in the block's Markdown.
- Rendered as a link; click navigates to the page. `Cmd+Click` opens it in the right sidebar.
- Referencing a non-existent page creates a **stub** (see §3.2) — navigable, shows linked references, gets a file only once content is added.
- Hovering a reference for a second shows a preview popover of the page's first ~10 blocks. It has no title (the link under the pointer is the name) and a page with nothing in it shows the `stub` / `empty` chip instead. Clicking the link while the preview is open closes it and navigates.

### 6.2 Renaming pages

Renaming a page rewrites every `[[Old Name]]` occurrence across the graph to `[[New Name]]` (case-insensitive match, preserving surrounding text), then renames the file. This is a single undoable operation and is the only cross-file write the app performs implicitly.

When the new name belongs to an existing page, Rename Page offers to merge the two pages. Confirming keeps the destination name and appends the source outline below its existing blocks. Both pages’ preambles are kept, page links follow the destination, and moved blocks keep their IDs. The source file moves to the Trash. Undo restores both pages and their links in one step.

### 6.3 Aliases

`alias:: AI, [[Machine Intelligence]]` gives a page alternative names. Put it in
the un-bulleted page preamble or the first block's properties. Commas separate
names; `[[...]]` is optional and keeps a comma inside a name, such as
`[[Doe, Jane]]`. Properties on later blocks do not define page aliases.
A closing `]]` must be followed by a comma or the end of the value, with optional
whitespace in between. An entry with other trailing text is ignored.

- Names are case-insensitive. Empty, invalid, self-referencing, and duplicate
  aliases are ignored. Date names remain reserved for their journal days.
- Alias names appear in `[[` autocomplete and page search. Links preserve the
  written alias and open the owning page, including sidebar views, previews,
  and page embeds. Aliases do not create separate files or All Pages entries.
- Backlinks and page-reference queries include references to the page's name
  and its aliases. Tags remain independent labels.
- A real page name takes precedence over an alias. If multiple pages claim an
  alias, it stays unresolved until the conflict is removed.
- Renaming the owning page preserves its aliases and links written with them.
  Removing an alias leaves those links pointing to an ordinary page or stub.
  Unlinked References continues to search the owning page's name.

---

## 7. Block references — `((block-id))`

### 7.1 Creating

- **Copy block ref**: block context menu → "Copy block reference" puts `((uuid))` on the clipboard and persists `id::` into the source file (§4.2).
- Typing `((` opens an autocomplete popup that searches block content across the graph; selecting a result inserts its reference (assigning a persisted id if needed).

### 7.2 Rendering

- A `((uuid))` renders as the **live content of the referenced block** (transcluded), visually distinguished (dotted underline). Children of the referenced block are not transcluded.
- Inline references show the first line without heading markers, retaining inline formatting at the surrounding text size. Search, autocomplete, and breadcrumb previews also omit heading markers. Markdown source keeps its heading markers. Full blocks and embeds retain heading styling.
- A referenced task block shows its checkbox inline. Clicking the checkbox toggles the source task in one undo step.
- The reference text acts as one link. Inner page refs, tags, and URLs use the surrounding text colour, without tag pills or external-link arrows. Images show their alt text, or just the filename when alt text is empty.
- Clicking the text navigates to the source block (its page, zoomed to the block). The transcluded text is not editable in place in v1.
- Visible references refresh when the source edit is saved, including while another block is being edited. The refresh preserves the active editor and caret.

### 7.3 Broken references

If the target id does not exist in the graph (deleted block, file removed), render `((uuid))` literally with a "broken reference" style. Never silently drop or rewrite it.

### 7.4 Deleting referenced blocks

Deleting a block that has incoming references prompts: *"This block is referenced in N places. Delete anyway?"* On confirm, the references become broken (§7.3). No automatic inlining.

### 7.5 Counting as a reference

A block reference to block B counts as a **linked reference to B's page** (it appears in that page's Linked References section, §9). An embed (§7.6) counts the same way.

### 7.6 Embeds — `{{embed …}}`

A block whose content contains `{{embed ((uuid))}}` or `{{embed [[Page Name]]}}` renders a **read-only transclusion** of the target:

- `{{embed ((uuid))}}` shows the referenced block **and its full subtree** (children included — unlike a plain `((ref))`, which shows only the one block's first line).
- `{{embed [[Page Name]]}}` shows that page's blocks.
- The transclusion is rendered as an indented, bulleted, read-only list. Clicking it navigates to the source (block or page). It is **not editable in place** (v1) — to edit, navigate to the source. This is the same read-only-list machinery as the tag view (§8.2).
- An embed registers as a reference to its target (§7.5): a block embed is a block reference, a page embed a page reference — so backlinks work.
- Nested embeds inside an embedded subtree render literally (not expanded), preventing cycles. Very large embeds are capped.
- **Editing:** the host block is edited as raw source — the focused block shows the literal `{{embed …}}` text; the rendered (unfocused) form shows the transclusion.
- **Liveness:** an embed reflects the source's current content on (re)load; a same-page edit refreshes it immediately, a cross-page source edit refreshes on next navigation/reload.
- An unresolved/broken embed renders the literal `{{embed …}}` text in a broken style; it is never rewritten.

`{{embed …}}` and `{{query …}}` (§17) are interpreted; any other `{{…}}` still renders literally and round-trips byte-stably.

---

## 8. Tags — `#tag`

**Design decision: tags are labels, not pages.** `#urgent` creates no page, has no content, and never appears in the page list or `[[` autocomplete.

### 8.1 Syntax

- `#word` — letters, digits, `-`, `_`, no leading digit requirement, terminated by whitespace/punctuation.
- `#[[multi word tag]]` — bracketed form for tags containing spaces. Despite the bracket syntax it is still a tag, not a page reference.
- Tags are case-insensitive (`#Urgent` ≡ `#urgent`); displayed lowercase.
- `#` followed by space or inside code spans/fences is not a tag.

### 8.2 Behavior

- Rendered as a chip. Clicking a tag opens a **tag view**: a generated, read-only result list of all blocks carrying that tag, grouped by page, each block rendered with breadcrumb and click-to-navigate. The tag view is not a page — it can't be edited, referenced, or linked to. A tag *can* be favourited, however (§11.1). Hovering one previews its first ~10 blocks, each line naming the page it is on.
- Typing `#` opens autocomplete over existing tags. In an inline page `tags::` property, bare and bracketed tag names also complete once a name has been started. Enter keeps the typed value unless an arrow key has selected a suggestion; clicking a suggestion also accepts it. Tab and Shift+Tab move between properties without accepting a suggestion. Preamble `tags::` values accept comma-separated bare names, `[[multi word]]`, `#word`, and `#[[multi word]]`. They remain page-scoped: tag results show the page once, without tagging its blocks. Page tags participate in completion, tag queries, counts, and rename; each page contributes one occurrence per distinct tag. Existing separators and spelling remain untouched until edited.
- Tag view groups follow the Linked References order: journal days newest first, then other pages alphabetically.
- Tag view groups and rows use the Linked References layout (§9.1): document order, nesting, shared breadcrumbs, and content zoom. Rows are read-only. Clicking a block's text or bullet opens the block, and images cannot be resized.
- A **Tags** entry in the left sidebar lists tags with usage counts, ordered most-used first; the displayed list is capped (15 in v1, later a setting). Clicking opens the tag view. The usage count is the number of occurrences (a tag appearing twice in one block counts twice).
- Tag occurrences do **not** appear in any page's Linked References (there is no page to link to).
- Renaming a tag (from the tag view's menu) rewrites all occurrences across the graph, same machinery as page rename.

---

## 9. Linked references

Every page (including journal pages and stubs) shows below its content:

### 9.1 Linked References

- All blocks anywhere in the graph whose content contains `[[This Page]]`, plus blocks containing a `((ref))` to one of this page's blocks (§7.5).
- Grouped by source page; each block rendered with its breadcrumb (page › ancestor blocks) and **editable in place**. Double-click plain text to edit; edits write through to the source page. A single click on plain text has no action.
- Journal groups come first, newest to oldest, followed by other pages alphabetically. Blocks within a group follow document order.
- The section and each group collapse with their chevron; a group's page name opens the page. Each breadcrumb entry opens its block. A block's bullet or number opens the block, and hovering a row highlights it. `Cmd+Click` or `Shift+Click` on the block's plain text, bullet, or number opens the block in the right sidebar. These modifiers also open page names, breadcrumbs, and inline links in the right sidebar.
- Separate hover hints explain editing over plain text and navigation over the bullet or number. Hints appear after the pointer rests for 350 ms and dismiss when the pointer leaves, on clicks, typing, scrolling, or when the window loses focus.
- A block whose ancestor is also a result is nested under that result. A breadcrumb already shown for the row above at the same level is not repeated.
- Headings show at body size, bold. Links in a block work as they do in the outline. All text in the section follows content zoom (`Cmd +/-`).
- A block matches if the reference appears in the block itself; ancestors/descendants of matching blocks are shown as context (one level of children, collapsed) but don't count toward the match total.
- Count badge in the section header. Section collapsed by default if count is 0 (hidden entirely).
- Self-references (a page linking to itself) are excluded.

### 9.2 Unlinked References

- Blocks containing the page's name as plain text (case-insensitive, word-boundary match) without brackets.
- Collapsed by default. Each entry has a **Link** button that wraps the matched text in `[[...]]` in the source block.

### 9.3 Index requirements

A page is written **2 s after the last keystroke**, and in any case no more than **10 s after the first unsaved edit** — the debounce alone is pushed back by every keystroke, so steady typing would otherwise defer the write indefinitely, while typing just slower than the debounce would write on every single character. Quitting or switching away from the app writes immediately, as do navigation, undo/redo and renames, so the wait is only ever the price of a crash. A save whose text matches what is already on disk writes nothing at all.

The reference index updates with the page (same cadence) and on external file changes. When a page keeps the same blocks in the same order, only the blocks whose text changed are rewritten; anything structural rebuilds the page's rows. Backlink lookup for a page must be O(incoming refs), not a graph scan — this is the primary job of `cache.db`.

---

## 10. Journal

- One journal page per calendar day, named by ISO date `2026-06-10`, displayed using the user's date format setting (by default the locale's own abbreviated form, `Jun 10, 2026` in US English), stored in `journals/`. New journals are created with ISO filenames.
- **Logseq compatibility:** journal files written by Logseq use the `yyyy_MM_dd` (underscore) filename form. These are recognized as journals and read normally.
- **Date identity is canonical.** Any spelling of a day — `2026-06-10`, `2026_06_10` — resolves to one journal identity (keyed by the ISO date). So an ISO `[[2026-06-10]]` reference links to an imported underscore-named journal file, with working backlinks, and navigation finds the existing file regardless of separator. The friendly display form — `[[Jun 10th, 2026]]`, which is what Logseq writes into imported notes — folds to the same identity too: it resolves to the day's file with working backlinks instead of becoming a separate stub. Only the one fixed spelling is read (abbreviated or full month, optional ordinal suffix and comma); the display format itself stays a display concern.
- **Today's page is the app's home view.** The journal home lists days in descending date order and opens at today. Future days with content appear above today; previous days appear below, infinite-scrolling backwards. Empty days are skipped except for today, which appears even when empty.
- Today's page (and only today's) is created lazily: the file is written on first content, but the page is always navigable.
- **Today opens ready to write** (§5.4): the caret starts in an empty block at the end of the day, since a journal is somewhere you go to write rather than read. Past days open quiet.
- **`Cmd+J`** takes you to today — every press, never a toggle. It opens the journal home (staying put when the feed is already showing, so holding it down doesn't cycle between two views) and puts the caret in today's writing block. That request is explicit, so unlike the automatic "opens ready to write" it fires however often it is asked for and *may* take the caret from another day in the feed. Today's own page is reached by clicking its heading.
- **The day rolls over live.** An app left open past midnight includes the new day in date order in the journal home itself; the day that just ended stays if it has content, like any past day. Clock and time-zone changes, and waking after sleeping through midnight, roll over the same way.
- A date-picker (Journal sidebar context menu → "Jump to Day…") jumps to any day, creating a stub for future/past days on demand.
- Journal pages are ordinary pages in every other respect: they can be referenced (`[[2026-06-10]]`), favourited, and they show linked references — this is what makes "what links to this day" work for date references. A date reference renders as the formatted display title ("Jun 10th, 2026") while the file keeps the stable ISO text (§5.1).
- Typing `/today`, `/tomorrow`, `/yesterday` in a block inserts the corresponding `[[date]]` reference. `/date` opens a calendar to insert `[[date]]` for any chosen day (§5.5.4); free-form natural-language date entry ("next friday") is deferred.

**Design note (deliberate):** Knopo *writes* journal references as the stable ISO date and renders the pretty title at display time, rather than storing the human title in the file — so changing the display format can never orphan a reference. It *reads* the friendly form as well, which is what makes a Logseq import link up without rewriting anyone's notes.

---

## 11. Favourites and recent pages

### 11.1 Favourites

- Any page (including journal pages) can be favourited via its page menu or sidebar context menu.
- Pages have a document icon and tags have a hash icon.
- Pages and tags share one list at the top of the left sidebar. Drag any favourite above or below any other favourite.
- The graph saves the order in `config.json` using the page names, tag names and the positions of the tags in the combined list. Older graphs start with their pages followed by their tags. The order survives cache deletion. Renaming a page or tag updates its favourite in place. Deleting a page removes its favourite.

### 11.2 Recent pages

- The sidebar's **Recents** section lists the last 20 distinct pages opened (navigations to a page or zoom into its blocks; sidebar previews don't count).
- Most recent first; visiting a listed page moves it to the top; favouriting does not remove it from recents.
- Stored in `cache.db` (acceptable to lose).

---

## 12. Navigation and search

- **Left sidebar**: Journal (home), Favourites, Recents, Tags, All Pages. macOS emphasizes the selected row while the sidebar has focus. When the same page appears in Favourites and Recents, only the chosen row is selected. Shown and hidden with `Ctrl+Cmd+S` or the toolbar's collapse button. The Favourites, Recents, and Tags sections are collapsible and remember their state. Favourites shows up to 15 pages and 15 tags in their saved order. Recents and Tags each show up to 15 entries. All Pages shows unnamespaced regular pages in a collapsible Pages section, followed by collapsible namespace sections, then journal pages in a final collapsible Journal section with formatted date titles and newest days first. All Pages sections start expanded, save their collapse state per graph, and temporarily reveal matching rows while filtering without changing that saved state.
- **Right sidebar**: stack of panes opened via `Cmd+Click` (or `Shift+Click`) on any page/block reference or sidebar entry (the Journal entry opens today's page); each pane closable; resizable divider; used for side-by-side reference work. The open panes and the dragged divider width are persisted per graph in `config.json`, so a graph reopens with its right sidebar as left. Resizing the window scales the main view and the panel proportionally (their ratio holds); once the main view is at its minimum useable width, further narrowing shrinks only the panel.
  Opening or reopening a pane moves it to the top, expands it, and scrolls it into view without taking keyboard focus. Block results scroll to the matching block instead of the pane header, falling back to the header if the block no longer matches. Each sidebar open cancels older block reveals in the sidebar.
- **Windows**: each **window** shows one graph; different windows may show **different** graphs (e.g. a roadmap graph beside a work graph). A new window (`Cmd+N`) — or tab — starts in the graph of the window it was opened from; at launch, with none to inherit from, in the last graph opened. Any windows showing the **same** graph share its data, undo stack, and index (the store is opened once per folder, never double-opened), while each keeps its own current page, navigation history, and right-sidebar panes.
- **Open Graph (`Cmd+O`)**: pick or create a graph folder; it opens in (switches) the **focused window only**, leaving other windows on their graphs. The last graph opened is reopened on next launch. Precedence at launch: `KNOPO_GRAPH` env var → last opened → `~/Documents/Knopo`.
- **Graph Settings (`Option+Cmd+,`)**: opens a sheet owned by the focused graph window.
- **Open in New Window** opens a page or tag in a separate window on the same graph. It is available in page headers, right-sidebar page cards, and the context menus for Recents, Tags, and Favourites in the left sidebar. These windows remember their last size and position separately from ordinary windows. It preserves block zoom and starts with empty navigation history and both sidebars hidden. Opening the window preserves the graph’s saved panes. Subsequent sidebar interactions work and persist as in any other window.
- **Search (`Cmd+K`)**: single dialog combining fuzzy page-name match (top section) and full-text and semantic block matches (below), with `Enter` to navigate and `Cmd+Enter` to open in right sidebar. Full-text index lives in `cache.db`. Block search is FTS5 **token-prefix** matching, so `log` matches `log`, `logsize`, `logging` (token starts) but not `catalog` (mid-word) — unlike `Cmd+F`'s substring match. Both halves are accent-insensitive, so `cafe` finds Café: block search folds through FTS5, page names through the same locale-independent folding. Full-text matches keep their order. Up to five results labeled **Similar** follow the first three text matches, or all of them if there are fewer. The dialog is a fixed size (it does not resize as results change).
- **Find in page (`Cmd+F`)**: a find bar scoped to the current view's outline(s) — matches the rendered (visible) text, highlights all matches with the current one emphasized, shows "n of m", and steps with `Cmd+G` / `Shift+Cmd+G`. On the journal home it spans all currently-rendered days. (Distinct from `Cmd+K`, which searches the whole graph via the index.)
- **Reveal in Finder**: the page menu (the header's ⋯ and a sidebar card's ⋯) shows the page's file in Finder. It is disabled for a stub, which has no file yet.
- **Breadcrumbs** when zoomed into a block: `Page › parent › parent`, each segment clickable.
- **Tabs**: a window holds native macOS tabs (`Cmd+T` for a new one), each its own view with its own current page, history, and right sidebar — and its own graph, so one window can hold tabs on several graphs. `Cmd+1`…`Cmd+8` select that tab and `Cmd+9` the last one, whichever it is; macOS supplies the rest (`Ctrl+Tab` to step through them, Window ▸ Move Tab to New Window to detach one).
- Back/forward navigation history (`Cmd+[`, `Cmd+]`), per tab. Returning to a main page restores the top visible outline block from the last visit in that tab. The window/tab title shows the current page's heading (including a `title::` override) or the section name.
- **Layout persistence**: the window's size and position are saved across launches (under a stable key in app preferences — SwiftUI's own window autosave is unreliable for this bare-SPM executable), as is the left sidebar's collapse/expand state; the right-sidebar panes and width persist per graph (above).
- **Content zoom** (`Cmd +` / `Cmd −` / `Cmd 0`): a global font-scale factor applied to the outline content of both the main view and the right pane, persisted per app. v1 scales block text (and everything derived from the base font); SwiftUI chrome titles and outline layout constants don't scale yet.

---

## 13. Editing semantics worth pinning down

- **Undo/redo** is per-session, global, and crosses block boundaries (a page rename or a multi-block paste is one undo step). During block editing, each typed word includes its leading whitespace. Editing at a new caret position starts another step. Consecutive deletions in the same direction share a step. Each paste or selection replacement is one step. Undo and redo restore the text and selection.
- **Copy** of a selected block subtree puts Markdown (with indentation) on the clipboard; **cut** writes the same Markdown and removes the blocks as one undo step (and writes nothing if the reference prompt in §7.4 is declined); **paste** of multi-line Markdown splits into blocks by list structure, or by lines if no list markers present. Text before, between, and after lists also becomes editable blocks, keeping fenced code together. Indented continuation lines stay with their list item, and property lines attach to the preceding block. Exception: pasting into a quote, fenced-code, or table block — or pasting table-shaped text — keeps the lines inside that block (each is a single multi-line block by design).
- Block paste accepts `-`, `*`, and `+` bullets with nested items. A standalone thematic break takes precedence over a list marker. Copied continuation lines that look like list items are escaped to preserve the block body on paste.
- **Numbered clipboard lists** use ordinary decimal Markdown at every nesting level. Copies rebase each copied sibling run to 1, and continuation/child indentation follows the emitted marker's actual width. Subtree and node-selection copy/cut share this writer; selection still includes only selected visible rows and the hidden descendants of selected folded blocks, without duplicating a zoom root's descendants. Continuation lines that look like numeric list markers are escaped outside code fences so they stay in the item’s body; block paste removes that escape layer. The clipboard omits numbering properties, other properties, and IDs under the existing copy policy. Numeric clipboard markers accept one to nine ASCII digits, `.` or `)`, and whitespace; an empty item also accepts the end of the line immediately after its marker. Letter and Roman-looking text is literal. Parsed numeric items receive Knopo properties and normalize starts to 1. Property-based pasted lists preserve their supplied keys. Recognition is limited to block paste; single-line editor insertion stays literal, and disk parsing keeps the bullet format.
- **Empty-placeholder paste** fills an empty leaf's existing ID and metadata with the first pasted root, provided its focused source is empty. Plain unmarked roots continue its numbering; new roots use Knopo properties. Explicit bullets clear the placeholder's numbering, while explicit numeric items keep an existing recognized property. Pasted user properties win on matching keys. Visible user properties prevent filling, so pasted roots go after that block. An empty zoom root follows the same checks while keeping existing children; remaining roots become children inside it. Paste is one undo step.
- **Image/PDF paste and drops** import files into `assets/` and insert their Markdown. Paste inserts at the caret; a drop inserts blocks at the drop point in one undo step. Undo removes the Markdown edit, but imported asset files remain.
- **Delete page** moves its file to the OS trash. Incoming `[[refs]]` now point to a stub; incoming `((refs))` become broken (§7.3) after the confirmation prompt (§7.4) — the prompt aggregates counts for the whole page.
- **Block selection.** `Esc` while editing selects the block. `↑`/`↓` move the selection and `Shift+↑`/`Shift+↓` extend or shrink it. `Enter` edits the anchor block. A second `Esc` clears the selection. While the outline still has focus, `Enter` resumes editing the last active block and either vertical arrow selects it again.
- Selected blocks have an inset, rounded highlight that turns grey when the outline loses focus or its window becomes inactive. Embeds and queries use a leading bar. Indent, move and delete act on the whole selection. Cut, Copy, Paste and Select All work from both the Edit menu and the keyboard. Select All selects every visible block in the outline. `Space` previews the selection's images in Quick Look (§5.4).

---

## 14. Performance targets

| Operation | Target |
|---|---|
| Cold start, 10k pages / 1M blocks | < 3 s to interactive (index from cache) |
| Full index rebuild (cache deleted) | < 60 s for the same graph |
| Open page with 200 linked refs | < 200 ms |
| Keystroke-to-render in editor | < 16 ms |
| Search-as-you-type results | < 100 ms |

---

## 15. Technology stack

Native macOS application written in **Swift**.

| Concern | Choice |
|---|---|
| UI chrome (sidebars, search palette, settings, navigation) | SwiftUI |
| Outline view | AppKit `NSTableView` with row reuse (virtualization for §14 targets) |
| Block editor | One shared `NSTextView` (TextKit 2) that moves to the focused block; unfocused blocks render as `NSAttributedString` |
| Editor syntax highlighting | Custom `NSTextStorage` attribute pass over the small inline grammar (Marklight-style); blocks are single paragraphs, so full re-highlight per keystroke is fine |
| Autocomplete (`[[`, `((`, `#`, `/`) | Hand-rolled popover UI |
| Block parser / serializer | Custom (§4.2 byte-stable round-trip requirement rules out off-the-shelf Markdown parsers) |
| Inline Markdown tokenization (rendering) | Custom tokenizer; optionally `swift-markdown` (cmark) for standard inlines |
| Index / cache (`cache.db`) | SQLite via GRDB; FTS5 for full-text search |
| Semantic retrieval | Multilingual E5 Small INT8 with ONNX Runtime and SentencePiece, 384-dimensional vectors and brute-force cosine kNN |
| Grounded answers | Foundation Models (`SystemLanguageModel`, macOS 26+), runtime availability-gated |
| External-edit detection | FSEvents |
| Fenced-code rendering | v1 renders monospace with the language tag shown but **no syntax highlighting** (Highlightr/tree-sitter deferred) |
| Math (`$...$`) | **Slipped from v1**: rendered as styled monospace source, not typeset (SwiftMath deferred) |
| Delete page | `NSWorkspace.recycle` (OS trash) |
| Undo | Custom global undo stack (§13), bridged to `NSUndoManager` |

Rationale for going native over a web-view shell (Tauri/Electron): the spec is macOS-only, and the hard runtime problems (virtualized outline, file watching, fast search) are easier with platform APIs. The accepted cost is building the focused-block editor (highlighting + autocomplete) by hand, since no ready-made Swift component implements a per-block editing model.

## 16. Out of scope (explicit)

Whiteboards; HTTP/API server; plugin system; sync/collaboration; mobile; **editable-in-place** embeds (read-only `{{embed …}}` is supported — §7.6); flashcards; PDF annotation; org-mode files; hierarchical tag semantics; encryption.

## 17. Queries — `{{query …}}`

A `{{query …}}` block renders a **read-only, live result list** of the blocks matching a closed filter expression (no Datalog). Phase 1 is implemented.

### 17.1 Phase 1 (implemented)

- **Syntax — two equivalent surfaces.** Shorthand, with bare filters implicitly AND-ed (`{{query #urgent TODO [[Project X]]}}`); and structured s-expressions for composition (`{{query (and #urgent (not DONE) (or #a #b))}}`).
- **Filters:** `#tag`, `[[Page]]` (links-to), task state (`TODO`, `DONE`, or `CANCELLED`, with `(task DONE CANCELLED)` matching either closed state), and properties (`key:: value`, `key::` for exists, or `(property "key" "value")`), combined with `and` / `or` / `not`.
- **Rendering.** Results render **in place inside the host block**, in document order among the page's other blocks — the same generated, read-only, grouped-by-page machinery as embeds (§7.6) and the tag view (§8.2): each result a bulleted, click-to-navigate row. Capped (50) with a "showing N of M" footer; the query never lists its own host block. A result's task checkbox toggles the **source** block in place (one undo step; likewise for checkboxes inside embeds) — clicking anywhere else on the row still navigates. Right-clicking a TODO result offers **Cancel Task** for its source block. A block that stops matching drops from the results on the next re-evaluation.
- **Editing & round-trip.** The host block stays editable: focused shows the raw `{{query …}}`, unfocused shows results. A malformed query renders literally and round-trips byte-stably (§4.2). Query criteria do **not** count as the host block's own references (no backlink pollution).
- **Evaluation.** Queries are pure functions of the `cache.db` index, compiled to parameterized SQL over its facet tables; re-evaluated when the index changes.

### 17.2 Deferred to later phases

Scope filters (`in-page` / `descendant-of`), journal-date ranges, output controls (`:sort` / `:group` / `:limit`), table rendering, and saved/named queries as navigable "query pages".

### Binding commitments (unchanged)

- **Index completeness.** The `cache.db` block index stores, per block, everything a query filters on: page references, block references, tags, block properties (`key:: value`), the task keyword, and the containing page's name and journal date.
- **Tag model unaffected.** Tags remain labels (§8). Queries are the mechanism for tag intersections, tag + page-ref combinations, and (later) date-range filters — which is why none of those warrant page-like tag semantics.

---

## 18. Settings

Settings have two ownership tiers and apply immediately:

| Surface | Setting | Default / behavior |
|---|---|---|
| General (`Cmd+,`) | Theme | Follow the system; light and dark overrides are app-wide. A legacy per-graph theme is imported once. |
| General | Animations | System follows macOS Reduce Motion. On and Off override it for Knopo's editing, folding, and panel animations in every graph. Defaults to System. |
| General | Body font weight | Medium; Light and Heavy are app-wide alternatives. |
| General | Page-link brackets | Hidden. |
| General | Journal date format | Abbreviated, long, numeric or ISO, each rendered by the OS in the user's locale - `Jun 10, 2026`, `10. Juni 2026`, `2026年6月10日`. App-wide, so every graph and window agrees. A custom Unicode pattern is the escape hatch, where `d{ordinal}` adds the locale's ordinal day. A legacy per-graph format is imported once. |
| General | Search model | Shows progress, cancellation and retry for the shared E5 download. |
| Graph Settings (`Option+Cmd+,`) | Search index | Shows stable logical size and can rebuild `cache.db` from Markdown without clearing recents. |

Zoom and line spacing remain View-menu actions (`Cmd +/-/0` and
`Control+Cmd =/-/0`) rather than Settings fields. Preferences sync,
custom fonts, accent colours, and additional themes are out of scope.

---

## 19. On-device AI

Knopo provides local semantic retrieval on macOS 14 and later and, where Apple Intelligence is available, grounded answers over the current graph. Neither capability requires an account, API key, telemetry, or a cloud service.

### 19.1 Semantic retrieval and Related

- On first launch, Knopo downloads multilingual E5 Small INT8 and its tokenizer (123 MB) in the background. Knopo verifies both files against pinned SHA-256 digests and stores one copy per user in Application Support, outside the graphs. Later launches resume interrupted transfers or retry failed downloads. Settings shows progress and lets you cancel or retry. Cancellation persists until you restart the download in Settings. Full-text search stays available throughout the download and indexing.
- After both files pass verification, each open graph starts indexing with the shared on-device E5 model. New graphs use the same model. Empty/property-only blocks, horizontal rules, and fenced code are excluded.
- Queries and blocks both use the `query: ` prefix and at most 512 tokens, including boundaries. Knopo averages the token vectors and normalizes the result to unit length. The vector, model and pooling version, and a stable content hash live in the rebuildable `block_embeddings` table in `.knopo/cache.db`. Saving or externally changing a page queues only missing, changed, or old-model blocks. An existing Apple index is replaced incrementally. Only vectors matching the current model participate in search. Deleted blocks lose their vectors.
- First-run backfill runs after the window becomes interactive, off the main actor, with visible progress. Failure never blocks launch or lexical search.
- A capped cosine scan ranks blocks by similarity to the query. `Cmd+K` filters weak matches and removes suggestions that repeat displayed text. **Related** follows Unlinked References and starts collapsed. It uses the same header and grouped block layout as Linked References. Its rows are read-only and open the source block. Pages follow their best match, with blocks in document order. Once the graph has indexed blocks, the collapsed header appears without a count. Expanding it runs the search with a stricter cutoff and shows the count when results arrive. Reopening it reuses the results, including empty results, until navigation, a zoom change or index completion. Page searches exclude the current page. When zoomed into one block, it searches from that block and can include others on the same page. Ask separately discounts the direction shared across a sample of the graph’s vectors when it selects evidence.

### 19.2 Ask Your Notes

- `Shift+Cmd+A` opens one focused question sheet. Return submits the question and Escape closes the sheet. Editing the question leaves the last response and its dates in place until the next request finishes. When the draft differs, the sheet identifies the question that produced the response. Each request is independent. Ask cannot edit the graph.
- Ask requires macOS 26, a supported Apple-silicon Mac, and Apple Intelligence enabled and ready. Knopo checks `SystemLanguageModel.default.availability` at runtime and explains the unavailable reason; the package deployment target remains macOS 14.
- For a recognized journal period, Ask first classifies the full question on this Mac to distinguish a general recap from a focused or incomplete question. It checks proposed topic words against the question without the date. Ask checks ambiguous scope once more if the proposed subject cannot be found or conflicts with a recap label. General recaps bypass keyword search. Incomplete requests prompt for a topic. For topic searches, Ask sends the question without the date to a fresh on-device language model session for a structured search plan. It extracts the topic in its original language, classifies the request and supplies an English version of the topic. No graph content is sent to this session. A request for clarification stops topic search. If the model drops a topic or its search finds nothing, Ask can recover an explicitly named subject from the question. If planning fails to run or decode, Knopo falls back to local English rules. Cancellation, model refusals and context overflow stop the request.
- Ask searches the original topic and any distinct English translation using exact-phrase, focused all-term and keyword searches. The keyword search uses up to ten distinct terms and requires at least two matches for multi-term topics. When E5 is available, Ask embeds each distinct topic once. Weighted reciprocal-rank fusion combines results within each language. Ask alternates the ranked lists starting with the original topic. Ask removes duplicate text and prefers evidence from more than one page.
- Requests to see original notes display up to six matching blocks without a second model call. Summaries, decisions, reasons, comparisons, examples and other questions use the remaining question and the retrieved evidence to generate a cited answer. When a question includes a recognized relative time window, Ask displays the inclusive journal range and applies it before ranking both full-text and semantic matches. The same range applies to translations, fallback searches and supporting context. Ordinary pages are excluded because their modification dates do not date individual blocks.
- Ask recognizes English relative periods including today, yesterday, this or last week, month or year, and rolling periods such as “past three weeks”. Rolling days and weeks include today. Rolling months and years start on the corresponding calendar date, clamped to the last day of the month. A rolling phrase such as “the past four days of rainfall” keeps the subject for the search. These limits come from the question text alone.
- Journal recaps read the selected dates directly. Ask interleaves four parts of the period, taking the first eligible block from each day before taking a second. Within each day, it samples from four parts of the outline and skips duplicate excerpts. It selects up to 512 excerpts for periods of up to a week and 128 for longer periods. Each excerpt is limited to 1,000 characters. The sheet identifies the evidence as a selection.
- When two to seven days have usable entries, Ask gives each day a separate prompt in chronological order. Each day contributes as many selected entries as fit its prompt. Otherwise Ask uses up to four batches. Recaps retain up to three cited highlights per batch, or six for a single batch, without another model pass. The model sees journal dates separately from the numbered text.
- For general requests to prioritize open tasks, Ask checks the indexed task state across the graph or within the selected journal dates. It shows up to six open tasks marked with `#urgent`, `#important`, `#critical`, a leading `[#A]` after the checkbox or TODO keyword, or a `priority` property set to high, urgent or critical. The marker check precedes the result limit. When no such markers exist, the on-device model can suggest up to six tasks from a sample of up to 64 open tasks that fit one prompt. It sees up to 300 characters per task. The result links to the original blocks and distinguishes suggestions from marked tasks and unranked examples.
- Topic answers start with up to 24 ranked blocks. A block’s parent and up to two direct children can add context. Each has its own block ID. Fenced code, property-only blocks and text in unsupported languages are excluded.
- On macOS 26.4 and later, Knopo measures the prompt, instructions and answer schema with the local model’s tokenizer. It reserves room for the response and session formatting within the model’s context window. Earlier versions use a conservative UTF-8 byte estimate. The question and numbered evidence share that budget. Knopo keeps complete blocks whenever possible and splits an oversized block at sentence boundaries. A single oversized sentence can span prompts.
- For topic questions, Knopo answers in one pass if the evidence fits. Otherwise it processes up to four batches in rank order, showing progress. If multiple batches yield supported claims, one final pass combines findings from across the batches. If synthesis cannot fit, cannot be decoded or yields no valid citations, Knopo keeps up to six supported findings. Before any findings are available, a context overflow or language rejection can trigger one retry with a smaller budget or stricter language filtering.
- Knopo checks each numbered citation against a short phrase copied from the supplied excerpt. Out-of-range numbers are rejected. An incorrect in-range number can be corrected only when the phrase identifies a unique sentence in the prompt. Intermediate claims retain their original citations so the final links open source blocks and show their original text. Claims with no valid citation are discarded. If none survive, Knopo labels and displays up to six direct matches without presenting a generated answer.

### 19.3 Privacy boundary

Graph names, questions, blocks, vectors, prompts, and answers stay on the device. Apple can fetch its model assets. Knopo requests each E5 file from a pinned GitHub release. If the transfer or verification fails, Knopo tries the same file from Hugging Face. Both sources use the same pinned sizes and SHA-256 digests. Requests to these hosts and their delivery networks contain no graph content. Removing `.knopo/cache.db` deletes all derived vectors without affecting source Markdown.
