# Strongbox UI - Design System

Dark-only, single-page internal tool. Small surface, but a real system: tokens + a handful of
reusable components, so a future page (or a second view on this one) drops in without guessing.

## Palette

CSS custom properties, defined on `:root`.

| Token | Value | Use |
|---|---|---|
| `--bg` | `#0d1117` | Page background |
| `--surface` | `#161b22` | Cards, header, form |
| `--surface-raised` | `#1c2129` | Table row hover, inputs |
| `--border` | `#30363d` | Hairlines, table rules |
| `--text` | `#e6edf3` | Primary text |
| `--text-muted` | `#8b949e` | Secondary text, labels |
| `--accent` | `#58a6ff` | Links, primary actions, focus ring |
| `--accent-hover` | `#79b8ff` | Primary action hover |
| `--danger` | `#f85149` | Errors, delete |
| `--warn` | `#d29922` | Text of marks and of the backup warning |
| `--warn-bg` | `#3a2e0e` | Background of marks and of the backup warning |
| `--success` | `#3fb950` | Save confirmation |

Palette is a muted GitHub-dark-adjacent scheme - legible, low-glare for a tool you'll have open
next to a terminal, and reuses hues you already associate with "code/infra tooling" rather than
inventing a new brand identity for an internal page.

## Type scale

System font stack (`-apple-system, "Segoe UI", sans-serif` - no webfont for an internal tool).

| Token | Size | Use |
|---|---|---|
| `--text-xs` | 0.75rem | Badges, labels, the project under a name |
| `--text-sm` | 0.875rem | Table body, form inputs |
| `--text-base` | 1rem | Body default |
| `--text-lg` | 1.25rem | Section headings |
| `--text-xl` | 1.75rem | Page title |

Monospace (`ui-monospace, "SF Mono", Consolas, monospace`) for secret names and revealed values:
these are identifiers/tokens, not prose.

## Spacing

4px base unit, exposed as `--space-1` (4px) through `--space-8` (32px), doubling: 1/2/3/4/6/8.
All padding/margin/gap in the CSS references these - no bare `px`/`rem` literals in component
rules.

## Components

- **Card** (`.card`): `--surface` background, `--border` hairline, `--space-4` padding, 8px
  radius. The table sits in a card; the toolbar (wordmark/search/action icons) deliberately does
  not - it sits directly on the page background.
- **Button** (`.btn`, `.btn-primary`, `.btn-ghost`, `.btn-danger`): primary = accent-filled for
  the one main affirmative action per surface (Save, Reload); ghost = bordered-only for secondary
  actions (Reveal, Copy, Cancel, Close); danger = red-outlined, fills solid red on hover, used
  only for Delete - and only rendered at all when editing an existing secret (a create-mode modal
  has no Delete button to show).
- **Input** (`.input`): consistent height/padding/border/focus-ring across text and password
  fields.
- **Badge** (`.badge`, `.badge-warn`): pill shape, `--text-xs`. Marks, in words, a target whose copy is
  out of date, that may hold a copy because a send was cut off, or whose contents are unknown, and a secret whose record is damaged or cannot be opened.
- **Notice** (`.notice`): a full-width strip above the table for the backup warning. Hidden when there is none.
- **Table** (`.table`): hairline row dividers, hover highlight via `--surface-raised`, monospace
  name column, fixed per-column widths (`table-layout: fixed`) so a long name or purpose
  ellipsizes instead of reflowing the whole table. The columns are Name, Sent to, Purpose, Last changed and Action. A
  project's secret shows the project under its name. Sent to wraps, so that a mark is never cut off, and names a target's project when another project has a target of the same name.
- **Modal** (`<dialog>` + `.modal`/`.modal-body`/`.modal-actions`): native `<dialog>` via
  `showModal()` - backdrop, focus containment, and Escape-to-close all come from the platform for
  free. Two instances: `#secret-modal` (add/update/delete a secret - one form, mode-dependent
  title, Delete button and read-only name) and `#reveal-modal` (a single revealed value + copy button). Actions split left
  (Save/Cancel, or just Close) vs. right (status text, and Delete when present) via
  `.modal-actions-left`/`-right`. Both are labeled via `aria-labelledby` pointing at their own
  `<h2>` and autofocus their first meaningful control.
- **Disclosure** (`.disclosure`): native `<details>/<summary>` styled to match the button
  language, used for the Settings popover. Closes on outside-click or Escape, matching the
  modals' Escape behavior.
- **Icon button** (`.icon-btn`): inline SVG (stroke=currentColor, no fill) instead of text, used
  for Settings (gear), Add (+), and per-row Reveal (eye) / Edit (pencil) / Copy, actions common
  enough to not need a label once learned. The action column shows two icons per row: Reveal
  opens `#reveal-modal`; Edit opens `#secret-modal` in edit mode. There is no whole-row click
  target; only the icons are interactive.

## Auth persistence

`strongbox serve token` makes the bearer token and puts it on the clipboard; the home folder keeps only its hash. The
page saves the token to `localStorage` after the first successful load, so you paste it once for each token. A 401
clears the saved copy, and a failed load opens the settings, where the server's text says what to do.

## Interaction notes

- Revealed secret values auto-close the reveal modal after 15s; Copy asks the server to
  put the value on the clipboard, and the server clears it 30s later if it still holds that value. The browser never
  reads or writes the clipboard itself.
- Names and notes are put in the page as text, never as markup, because any program can write them.
- The value field is emptied whenever its form closes: Save, Delete, Cancel, Escape or a click beside it.
- The value field holds one line. A paste or drop with a line break is refused with the command that takes several lines.
- A new secret's owner is filled in from the name's prefix (`tools.` gives `tools`) until you type one.
- Focus states: buttons get an `--accent` outline (`:focus-visible`); text inputs get an
  `--accent`-tinted box-shadow ring instead (`.input:focus`) - visually different treatment, same
  purpose. Keyboard nav matters even on a one-person tool - you'll tab through this at 2am during
  an incident.
- Empty states are context-dependent: "no secrets loaded" (nothing fetched yet) reads differently
  from "no secrets match "x"" (loaded, but the search filtered everything out) - same `#empty`
  element, different copy depending on which case it is.
- Every failed action shows the server's own text, or says that the page's server is not running when there is no
  answer. The page runs one change at a time: until it ends and the list is loaded again, Save and Delete
  say that a change is still running.
