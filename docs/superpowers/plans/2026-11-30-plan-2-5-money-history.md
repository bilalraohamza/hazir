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
- [x] Tests: each tab shows its name at the top; scrolling collapses the shared header; the Spending month row stays pinned; placeholders show the new text; light and dark build.
- [x] Commit `feat: shared tab header`.

### Task 2: Ledger queries for history

**Files:** `lib/features/ledger/ledger_service.dart`, `lib/features/agent/tools/read_tools.dart`, tests.

**Interfaces (produced):**
- `EntryFilter` is an immutable value key with `copyWith` and optional `accountId`, `categoryId`, `kind`, `from` (inclusive), `to` (exclusive) and `noteContains` (literal, case-insensitive). `EntryKind` values are `expense`, `income` and `transfer`.
- `Future<List<EntryRow>> entryRows(EntryFilter f, {int limit = 50, int offset = 0})` pages by date then ID, newest first. A joined row has its transaction and names, lock state, direction and an unsigned amount for the appropriate leg. Cross-currency transfers without an account filter also carry the received amount.
- `Future<EntryTotals> entryTotals(EntryFilter f)` and `entryTotalsForIds(List<int> ids, {int? accountId})` return counts, per-currency amounts, converted sums for each side, completeness, sorted missing currencies and net when complete. Convert each amount at its stored day before summing. Transfers affect totals from one account's point of view only.
- `Future<({int accounts, int categories})> entryDistinct(EntryFilter f)` counts across all matches, including both sides of transfers.
- `Future<IncomeSummary> income(DateTime from, DateTime to, {int? accountId, int? categoryId})` shares the category summary query with `spending`. `IncomeSummary` aliases `SpendingSummary`.
- `Future<AccountMonth> accountMonth(int accountId, DateTime month)` totals the account's movements in its own currency and excludes opening balances.
- `watchEntryRows`, `watchEntryTotals`, `watchEntryDistinct`, `watchAccountMonth` and `watchIncome` use LedgerService's existing refresh stream.
- `get_entries` uses the shared rows and totals queries. It adds `net` and `missing_currencies` to its existing response fields and keeps incomplete converted totals null.
- [x] Tests: capture legacy totals before the refactor. Cover filtering and literal notes, stable paging, transfer legs, archived rows, rates and rounding, distinct counts, ID selection, category and account-month summaries, watch updates and agent response compatibility.
- [x] Commit `feat: ledger queries for history`.

### Task 3: Account history screen

**Files:** `lib/features/wealth/account_history_screen.dart` (new), `lib/app/router.dart`, `lib/features/wealth/wealth_screen.dart`, tests.

- Route `/account/:id`. Tapping an account row in Wealth opens it (today it opens the edit sheet).
- Layout as in `docs/design/history/wealth-history-*.html`: back arrow, the account name as title, a pencil button that opens the existing AccountEditSheet; balance (Bricolage 44), "<currency name> account"; month row with arrows; two boxes "Money in" (gain) and "Money out" (warning) for the month; entries grouped by day ("Today", "Yesterday", "Mon 23 Nov"), each row: duotone category icon (muted), title (note or category), meta (category, or "To Alipay" / "From WeChat" for transfers), signed amount on the right in its color. Tapping a row opens the entry form in edit mode. The shared add button adds an entry with this account preselected.
- Lazy list with paging (`entryRows` offset).
- Archived accounts open read-only (no add button), with a muted "Archived" line under the title.
- If the account is deleted while the screen is open, pop back to Wealth.
- [x] Tests: opens from Wealth; month switch updates totals and list; transfer rows show the other side; edit from a row; archived read-only; deleted account pops; light and dark.
- [x] Commit `feat: account history`.

### Task 4: Cash flow tab with Income view

**Files:** `lib/features/spending/spending_screen.dart` (rename the class to `CashFlowScreen` in a new `lib/features/cashflow/` folder if that keeps things clearer), `lib/app/router.dart`, the tab definitions, tests.

- Tab label "Cash flow". The route path must stay valid: use `/cashflow` and redirect the old `/spending` path to it. Don't build the path from the label (a space breaks it).
- Spending | Income switch (the brass segmented control, same as Wealth's Combined | By currency) and the month row, pinned under the header (Task 1).
- Spending view: unchanged content.
- Income view: "Earned in <Month>" and the total (Bricolage 44), then income categories with count, amount and the thin bar, like Spending. Tapping a category opens its entries (reuse the category entries screen). A muted note at the bottom: "Transfers between your own accounts and opening balances are never counted as income."
- An "All entries" row at the bottom of both views, opening Task 5's screen.
- The empty states: "No spending recorded in <Month>." / "No income recorded in <Month>." with an Add button for that kind.
- [x] Tests: tab label and route; old route redirects; switch between views keeps the month; income totals equal `income()`; empty states; light and dark.
- [x] Commit `feat: cash flow tab with income`.

### Task 5: All entries

**Files:** `lib/features/history/all_entries_screen.dart` (new), `lib/features/history/entry_filter_sheet.dart` (new), router, tests.

- Route `/entries`, optionally opened with a preset filter (from Cash flow: the viewed month).
- Layout as in `docs/design/history/all-entries-*.html`: back arrow, title "All entries"; a search field (note contains, debounced 250 ms); a segmented control All | Spending | Income | Transfers; filter chips that wrap: month (with "All time"), account, category. An active chip uses the `bubble` fill. Each chip opens a sheet to choose.
- Totals card: In (gain), Out (warning), Net (ink), from `entryTotals`, with a muted note when some currencies couldn't be converted.
- List grouped by day, paged, rows follow the Global Constraints meta rule.
- Empty result: "No entries match these filters." with a "Clear filters" button.
- [x] Tests: each filter alone and combined; totals follow filters; meta rule (account shown only for multi-account lists); search debounce; empty state and clear; light and dark.
- [x] Commit `feat: all entries with filters`.

### Task 6: Select and bulk delete

**Files:** `lib/features/ledger/deletion_service.dart`, `lib/features/history/all_entries_screen.dart`, `lib/ui/widgets/deletion_feedback.dart`, tests.

- `DeletionService.deleteMany(List<int> transactionIds) -> DeletionReceipt`: one database transaction, all or nothing; a transfer is one transaction, so selecting it removes both sides. The receipt's `restore()` brings every entry back with the same ids and values.
- Select mode in All entries: "Select" turns rows into checkable rows (round check, brass when checked); the header shows "<n> selected" with a close button and "Select all" (all entries matching the current filters, not only loaded ones); a bottom bar shows "<n> entries" and "Total −¥128.00" (signed, from `entryTotals` over the selected ids) and a red "Delete <n> entries" button.
- Confirm dialog: "Delete <n> entries?" body "Balances and totals will change." buttons Cancel and red Delete. After deleting, the existing Undo bar (theme-aware) with "Undo" for 8 seconds.
- [x] Tests: delete several; a transfer in the selection; Undo restores ids, values and balances; Select all with a filter; failure rolls back everything; light and dark.
- [x] Commit `feat: select and bulk delete`.

### Task 7: Docs, device check

- Update the design document: tab names (Chat, Wealth, Cash flow, Goals, Upcoming), the header rule, the color rule above, money history.
- Build the signed release split APKs. Rao installs and checks: tap WeChat in Wealth, switch months, Cash flow Income view, All entries with an account filter, select three entries and delete then Undo, collapsing headers in light and dark.
- Phone review follow-up: use one sliding indicator with stable labels across Cash flow, All entries, Wealth, the Settings theme picker, and the entry form. Keep the Wealth layout and reserve the summary space during Cash flow and All entries loading. Verify Cash flow switching with the header collapsed.
- Chat follow-up: preserve the reading position on Confirm, Edit, and Undo. Keep the tab bar in the shell layout so the composer settles above it as the keyboard closes.
- [x] Phone check passed on 2026-12-06. Rao confirmed the in-place update and Task 7 checks on the signed ARM64 release (`com.rao.budget_app`, version code `2001`). The retest covered segmented controls, Chat Confirm, Edit, and Undo, and keyboard dismissal with the composer still focused. APK SHA-256 `446610b9c10ce8ebb96ce4074bd8bdc096c7d95152d27de85a51dc1bd46d10de`.
- [x] Commit `docs: plan 2.5 complete`.

## Decisions from the understanding check (2026-11-30)

These answers are part of the plan. Where they differ from a task above, these win.

### Task order
1. Task 1 builds the generic header with a `pinnedBottom` slot and pins the existing month row on Spending; its tests use that. Task 4 adds the Spending | Income switch to the pinned slot and tests it. Task 5 adds the "All entries" row to Cash flow (Task 4 doesn't), so no task links to a route that doesn't exist yet.

### Header and scaffold (Task 1)
2. Adapt `AddEntryScaffold` to take a sliver header instead of a fixed `PreferredSizeWidget`, keeping its add-button clearance, hide-on-scroll behaviour and reduced-motion handling. A screen whose content doesn't scroll (the Goals and Upcoming placeholders) simply never collapses; no special case.
3. Wealth keeps all of its current content (headline without decimals, currency share bar, converted subtotals, rate attribution). Task 1 only changes the header and moves "Everything you have, in <currency>" under the title, above the total. The mockup's other differences on Wealth are not changes.

### Totals and missing rates (Task 2)
4. `EntryTotals` keeps per-currency amounts always. For the main-currency figures it has a `convertedSum` (the part that converts), a `complete` flag and `missingCurrencies`. `net` is set only when both sides are complete, otherwise null. The UI shows the converted sum with a muted note such as "Not counted: PKR, no rate".
5. `get_entries` keeps its current fields and meaning (`total: null` with `rates_missing: true` when a side is incomplete), so the agent contract doesn't change. Add `net` (null unless complete) and `missing_currencies`; don't send the partial sum to the agent, because it could quote it as the full total.

### Amounts and transfers (Tasks 2, 3, 5)
6. Account history's Money in and Money out boxes are in the account's own currency (no conversion needed).
7. In unfiltered All entries, a transfer row has the title "Transfer", the meta "WeChat to Alipay", the sent amount on the right in ink, and for a cross-currency transfer the received amount under it in muted text ("received ¥122.00"), like the chat card. It stays out of In, Out and Net. With an account filter, it shows "To Alipay" or "From WeChat" and that account's own leg, signed and colored as money out or in.

### Archived and missing accounts (Task 3)
8. Archived accounts in Wealth: tapping the row opens their history read-only; Unarchive stays as the row's trailing action. In an archived account's history: no pencil, no add button, and tapping an entry shows a snackbar "Unarchive this account to edit its entries" instead of opening the editor.
9. If the account is deleted or doesn't exist (for example opened by URL), pop if possible, otherwise go to `/wealth`.

### Category details, filters and rows (Tasks 4, 5)
10. Generalize `CategoryEntriesScreen` to handle income categories too, keeping the existing Spending interactions (swipe-to-delete with Undo) and its own converted line.
11. "All entries" from Cash flow opens with only the month preset, from either view. Its row keeps the muted subtext "Spending, income and transfers".
12. All entries rows open the entry editor (same archived-account rule as decision 8). The account and category pickers include archived items in a separate "Archived" group, only when they have matching entries.

### Full-result behaviour and selection (Tasks 5, 6)
13. Whether rows show the account name is decided from the complete filtered result (a distinct-account count query), not the loaded page. Same for the category rule.
14. Add `entryTotalsForIds(List<int> ids)` for the selection footer.
15. "Select all" captures the ids matching the filters at the moment it is tapped.
16. If any captured id is missing or no longer matches the frozen selection filter when deleting, nothing is deleted: show "Some entries changed. Nothing was deleted." and refresh the list and selection. Same all-or-nothing rule as single delete.
17. In select mode, the search field, the type switch, the filter chips and the add button are hidden; the totals card for the current filters stays at the top; the footer shows the selected count and the selected total.

### Router and colors (Tasks 4, 7)
18. Tab paths become explicit constants (`/chat`, `/wealth`, `/cashflow`, `/goals`, `/upcoming`), not built from labels. `/spending` redirects to `/cashflow`.
19. Colors: the Income view's headline and category amounts stay ink, like the Spending view and the mockup. `gain` is for money-in rows and the In and Money in totals in history lists; `warning` for money-out rows and the Out and Money out totals; transfers ink. The design document wording is updated in Task 7, as planned.
20. The month row keeps today's rule: Next is disabled in the current month.

### Mockup details
21. Account history includes the muted "Balance" label above the balance. Transfer rows follow decision 7, not the mockup's "Transfer to Alipay" title. A row never repeats the category in the meta line when it is already the title.
22. All entries gets the shared add button. It prefills from the filters: the account if exactly one is filtered; the kind from the type switch (Spending is expense, Income is income, Transfers is transfer, All is expense); the category if exactly one is filtered and it matches that kind.
23. Scrolled tabs keep today's behaviour: the add button hides while scrolling down and returns on scrolling up, and the bottom navigation stays.

### Account history follow-up (Task 3)
24. History's Add form preselects the viewed account. The date defaults to today in the current month or the last day at local noon in a past month, and remains editable.
25. For a locked row, use "Unarchive this account to edit its entries" when the viewed account is archived. If the viewed account is active and only the transfer counterparty is archived, name that account, for example "Unarchive Alipay to edit this transfer."
26. Test that changing a page-two entry amount without changing its date refreshes that row and the monthly totals while the first page's contents stay the same.


### Cash flow follow-up (Task 4)
27. Spending and Income category details use Account History's archived-account edit lock and show "Unarchive this account to edit its entries". Swipe-to-delete remains available with confirmation and Undo.

### All entries follow-up (Task 5)
28. Archived picker options qualify only when choosing them would match an entry under the other current filters. Ignore that picker's own selection for eligibility. Either side of a transfer qualifies an archived account. Keep a selected filter visible and clearable after a later change yields zero matches.
29. Hide Add when an archived account is explicitly filtered. Otherwise use the kind, active account, and compatible active category prefills. The date remains editable. Prefill today for All time and the current month, or the last day at local noon for a past month.
30. If both sides of a transfer are archived, name both in the lock message even with an account filter. If the explicitly filtered account is the only archived account on the row, use "Unarchive this account to edit its entries". Otherwise name the archived account and say whether editing the entry or transfer is blocked.
31. Leave Select out of the Task 5 header. Add it with working selection in Task 6.
32. Open `/entries` directly on All and All time. Cash flow opens it with only the viewed month preset. Back returns to the previous page, or to Cash flow when opened directly. Clear filters clears every filter and the pending note search, including a preset month.
33. The month picker can find entries with future dates already supported by the entry form. Add keeps today as its editable default under a future-month filter. The archived pickers use the visible search text on open, while the list keeps its 250 ms debounce.

### Select and bulk delete follow-up (Task 6)
34. Edit-locked entries, including entries on archived accounts, can be selected and deleted after confirmation.
35. Entering selection applies the visible note search immediately, cancels its pending debounce, and freezes the effective filter. Select all captures matching IDs with a single full-result query. Opening the confirmation freezes the IDs used for its count and deletion.
36. Keep `deleteMany(List<int> transactionIds)`. In one outer database transaction, validate the captured IDs for existence and membership in the frozen filter, then call deleteMany. A missing or out-of-filter ID aborts the whole batch with "Some entries changed. Nothing was deleted." Offer Undo only after the outer transaction commits.
37. Cancel keeps the selection. Success exits selection and offers the eight-second Undo. Undo restores entries in the normal filtered view. After a stale failure, refresh the list, stay in selection, and keep only still-matching IDs from the original selection checked.
38. Keep the full-filter totals card. The selected footer uses `entryTotalsForIds` with the frozen account perspective and shows an unavailable total when Net cannot be calculated.
