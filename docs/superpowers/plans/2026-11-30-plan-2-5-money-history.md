# Plan 2.5: Money History, Cash Flow and Shared Headers

> **For agentic workers:** Follow AGENTS.md. One task at a time; each task starts with failing tests and ends with a commit and push. Steps use checkbox (`- [ ]`) syntax.

**Goal:** Rao can see and manage every entry, not only spending: per-account history from Wealth, an Income view next to Spending in a tab renamed Cash flow, an All entries list with filters and totals, and safe bulk delete. Every tab gets the same header.

**Architecture:** No new tables. LedgerService gets plain query methods (entries with filters, totals, income summary, account month summary) that the screens and the agent's read tools share, so a number is the same everywhere. New screens use the existing widgets, AppColors tokens and Phosphor icons. A shared TabHeader (large title that collapses on scroll) replaces the per-tab headers.

**Tech Stack:** existing stack. No new packages.

**Spec:** `docs/superpowers/specs/2026-11-25-budget-app-design.md`, plus the approved mockups in `docs/design/history/` (open the HTML files in a browser). Plan 2 is complete; its fix batches changed the chat and agent code.

**Not in this plan:** budget limits and Upcoming (plan 3), goals and debts (plan 4). Goals and Upcoming tabs stay visible with better placeholder text.

## Global Constraints

- All numbers on these screens come from LedgerService queries. The agent's read tools call the same queries. Add a test for each new query that compares it with the agent tool's result where both exist.
- Colors: money out amounts use `warning` (red in both modes, the mode's own shade), money in uses `gain`, transfers use `ink`. The Cash flow tab's Spending view keeps category amounts in `ink` (everything there is spending). Update the design document where it says expenses are "ink, not red": that rule now applies only to the Spending view.
- Transfers between Rao's own accounts and opening balances never count as income or spending anywhere.
- A row shows the account name only when the list contains more than one account; it shows the category only when the list is not filtered to one category. Transfers show the other side ("To Alipay", "From WeChat").
- Copy rules from plan 1: sentence case, no middle dots, no long dash, real minus sign, Bricolage for amounts, Instrument for text.
- Light and dark use the same layout. Check every new screen in both.

## Review Focus

1. A month with entries in three currencies and one missing rate: totals show what converts, mark the rest, never crash.
2. Bulk delete of entries that include one side of a transfer: the whole transfer goes, balances stay correct, Undo restores everything.
3. Filters that match nothing: a clear empty state, totals at zero, no error.
4. Renaming or archiving an account while its history screen is open: the screen updates or closes cleanly.
5. Very long lists (a year of entries): scrolling stays smooth (lazy list, paged queries).

---

### Task 1: Shared tab header and placeholder text

**Files:** `lib/ui/widgets/tab_header.dart` (new), `lib/features/wealth/wealth_screen.dart`, `lib/features/spending/spending_screen.dart`, `lib/ui/widgets/placeholder_tab.dart`, tests.

- `TabHeader`: a `SliverAppBar.large`-style header. Expanded: tab name at about 30 px on the left, the settings gear on the right. Collapsed (after scrolling): the same name at about 19 px in a 56 px bar with a hairline under it. Takes an optional `pinnedBottom` widget that stays under the collapsed bar.
- Wealth: title "Wealth"; under it the muted line "Everything you have, in <main currency name>", then the total, then Combined | By currency and the accounts.
- Cash flow (Task 4 renames the tab): title "Cash flow"; `pinnedBottom` holds the Spending | Income switch and the month row.
- Goals and Upcoming: title as now, and the body text becomes:
  - Goals: "Save toward things like a laptop or a trip home. Coming in a later update."
  - Upcoming: "See bills and income before they arrive, with reminders. Coming in a later update."
- Chat keeps its small fixed title (it scrolls from the bottom).
- [ ] Tests: each tab shows its name at the top; scrolling collapses it; the pinned switch stays visible after scrolling on Cash flow; placeholders show the new text; light and dark build.
- [ ] Commit `feat: shared tab header`.

### Task 2: Ledger queries for history

**Files:** `lib/features/ledger/ledger_service.dart`, `lib/features/agent/tools/read_tools.dart`, tests.

**Interfaces (produced):**
- `class EntryFilter { int? accountId; int? categoryId; EntryKind? kind; DateTime? from; DateTime? to; String? noteContains; }` with `EntryKind { expense, income, transfer }`.
- `Future<List<EntryRow>> entryRows(EntryFilter f, {int limit = 50, int offset = 0})`: newest first. `EntryRow` carries the transaction, its account and category names, the other account for transfers, and the signed amount from the filtered account's point of view (out negative, in positive) when an account filter is set.
- `Future<EntryTotals> entryTotals(EntryFilter f)`: count; money in and money out per currency; each converted to the main currency at the entry's own day (null plus `missingCurrencies` when a rate is missing); net. Transfers follow the rule already used by `get_entries` (neither in nor out without an account filter; in or out for the filtered account).
- `Future<IncomeSummary> income(DateTime from, DateTime to)`: same shape as `spending`, for income categories.
- `Future<AccountMonth> accountMonth(int accountId, DateTime month)`: money in and money out for that account and month.
- `get_entries` and its `totals` use `entryRows` and `entryTotals`; remove the duplicate code from the tool.
- [ ] Tests: each query on a seeded database with three currencies and a missing rate; transfers counted correctly with and without an account filter; opening balances never counted; `get_entries` totals equal `entryTotals`; paging returns stable order.
- [ ] Commit `feat: ledger queries for history`.

### Task 3: Account history screen

**Files:** `lib/features/wealth/account_history_screen.dart` (new), `lib/app/router.dart`, `lib/features/wealth/wealth_screen.dart`, tests.

- Route `/account/:id`. Tapping an account row in Wealth opens it (today it opens the edit sheet).
- Layout as in `docs/design/history/wealth-history-*.html`: back arrow, the account name as title, a pencil button that opens the existing AccountEditSheet; balance (Bricolage 44), "<currency name> account"; month row with arrows; two boxes "Money in" (gain) and "Money out" (warning) for the month; entries grouped by day ("Today", "Yesterday", "Mon 23 Nov"), each row: duotone category icon (muted), title (note or category), meta (category, or "To Alipay" / "From WeChat" for transfers), signed amount on the right in its color. Tapping a row opens the entry form in edit mode. The shared add button adds an entry with this account preselected.
- Lazy list with paging (`entryRows` offset).
- Archived accounts open read-only (no add button), with a muted "Archived" line under the title.
- If the account is deleted while the screen is open, pop back to Wealth.
- [ ] Tests: opens from Wealth; month switch updates totals and list; transfer rows show the other side; edit from a row; archived read-only; deleted account pops; light and dark.
- [ ] Commit `feat: account history`.

### Task 4: Cash flow tab with Income view

**Files:** `lib/features/spending/spending_screen.dart` (rename the class to `CashFlowScreen` in a new `lib/features/cashflow/` folder if that keeps things clearer), `lib/app/router.dart`, the tab definitions, tests.

- Tab label "Cash flow". The route path must stay valid: use `/cashflow` and redirect the old `/spending` path to it. Don't build the path from the label (a space breaks it).
- Spending | Income switch (the brass segmented control, same as Wealth's Combined | By currency) and the month row, pinned under the header (Task 1).
- Spending view: unchanged content.
- Income view: "Earned in <Month>" and the total (Bricolage 44), then income categories with count, amount and the thin bar, like Spending. Tapping a category opens its entries (reuse the category entries screen). A muted note at the bottom: "Transfers between your own accounts and opening balances are never counted as income."
- An "All entries" row at the bottom of both views, opening Task 5's screen.
- The empty states: "No spending recorded in <Month>." / "No income recorded in <Month>." with an Add button for that kind.
- [ ] Tests: tab label and route; old route redirects; switch between views keeps the month; income totals equal `income()`; empty states; light and dark.
- [ ] Commit `feat: cash flow tab with income`.

### Task 5: All entries

**Files:** `lib/features/history/all_entries_screen.dart` (new), `lib/features/history/entry_filter_sheet.dart` (new), router, tests.

- Route `/entries`, optionally opened with a preset filter (from Cash flow: the current month).
- Layout as in `docs/design/history/all-entries-*.html`: back arrow, title "All entries", a "Select" text button on the right; a search field (note contains, debounced 250 ms); a segmented control All | Spending | Income | Transfers; filter chips that wrap: month (with "All time"), account, category. An active chip uses the `bubble` fill. Each chip opens a sheet to choose.
- Totals card: In (gain), Out (warning), Net (ink), from `entryTotals`, with a muted note when some currencies couldn't be converted.
- List grouped by day, paged, rows follow the Global Constraints meta rule.
- Empty result: "No entries match these filters." with a "Clear filters" button.
- [ ] Tests: each filter alone and combined; totals follow filters; meta rule (account shown only for multi-account lists); search debounce; empty state and clear; light and dark.
- [ ] Commit `feat: all entries with filters`.

### Task 6: Select and bulk delete

**Files:** `lib/features/ledger/deletion_service.dart`, `lib/features/history/all_entries_screen.dart`, `lib/ui/widgets/deletion_feedback.dart`, tests.

- `DeletionService.deleteMany(List<int> transactionIds) -> DeletionReceipt`: one database transaction, all or nothing; a transfer is one transaction, so selecting it removes both sides. The receipt's `restore()` brings every entry back with the same ids and values.
- Select mode in All entries: "Select" turns rows into checkable rows (round check, brass when checked); the header shows "<n> selected" with a close button and "Select all" (all entries matching the current filters, not only loaded ones); a bottom bar shows "<n> entries" and "Total −¥128.00" (signed, from `entryTotals` over the selected ids) and a red "Delete <n> entries" button.
- Confirm dialog: "Delete <n> entries?" body "Balances and totals will change." buttons Cancel and red Delete. After deleting, the existing Undo bar (theme-aware) with "Undo" for 8 seconds.
- [ ] Tests: delete several; a transfer in the selection; Undo restores ids, values and balances; Select all with a filter; failure rolls back everything; light and dark.
- [ ] Commit `feat: select and bulk delete`.

### Task 7: Docs, device check

- Update the design document: tab names (Chat, Wealth, Cash flow, Goals, Upcoming), the header rule, the color rule above, money history.
- Build the signed release split APKs. Rao installs and checks: tap WeChat in Wealth, switch months, Cash flow Income view, All entries with an account filter, select three entries and delete then Undo, collapsing headers in light and dark.
- [ ] Commit `docs: plan 2.5 complete`.
