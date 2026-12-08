# Plan 3 — Budget limits and Upcoming

> Draft for review. Decisions marked confirmed reflect Rao's feedback. Other rules remain proposed. Follow AGENTS.md and take one approved task at a time, starting with focused tests that fail for the intended reason.

**Goal** Add monthly expense-category limits, one-time and recurring Upcoming items, Android reminders, and a shared month-end affordability calculation.

**Baseline** `main` at `cc590d2`, with Plan 2.5 complete. The design is in [the Hazir spec](../specs/2026-11-25-budget-app-design.md), §§6–9. The [Plan 2 agent decisions](2026-11-28-plan-2-agent-chat.md) govern the existing tool and confirmation behavior. The [Plan 2.5 decisions](2026-11-30-plan-2-5-money-history.md) govern calendar months, Cash flow navigation, and missing-rate reporting. The budget layout is approved in Task 2. Upcoming layouts are still subject to review.

## Scope and shared rules

- Use integer minor units, `Money`, `Decimal`, and the existing `convert` function. Keep original currency and transaction data. Start with CNY, PKR, and USD, which the current money registry supports.
- Use local calendar days and months. A period ends just before the next month's first local day. Expense-category usage includes posted expenses and excludes opening balances, income, and transfers.
- Scheduled items and reminders have no ledger effect before confirmation. Goals, debts, and credit-account behavior remain in Plan 4.
- Keep the current large-entry confirmation threshold separate from monthly budget warnings. Use the existing design tokens, shared headers, and entry form.
- Give each task its own focused red and green runs, full `flutter test` and `flutter analyze`, and review before starting the next task. Commit or push according to Rao's instructions for that task.

## Decisions for review

1. **Monthly rollover and expense-date FX (Task 1).** Confirmed: the current month's limit can be increased or decreased. Each new month starts with the preceding month's limit and currency, with spending starting at zero. A change in the current month affects that month and the amount carried into later months. Earlier months retain the limits they had. Track progress in the budget currency, normally CNY for Rao. A CNY expense counts directly toward a CNY budget. A PKR expense also counts toward that budget after conversion to CNY using the snapshot for the expense's own local date. Each date uses its own quote. This replaces the monthly fixed-rate proposal and clarifies the design spec's currency comparison.
   - If the required currency pair is unavailable on the expense's date, show known spending and the excluded expense count. Withhold a definitive percentage and crossing warning while incomplete. Same-currency expenses need no quote. Preserve the stored transaction FX day and Cash flow accounting behavior.
2. **Threshold crossings (Tasks 1, 2, and 7).** Confirmed: warn at 50%, 80%, and 100%. These replace the design spec's default thresholds. Settings can adjust the three levels. Proposed delivery: a committed expense or edit warns when it takes usage from below a threshold to at or above it. A later genuine recrossing can warn again. Reloads, FX refreshes, and threshold edits update the displayed state. Show immediate feedback on manual saves and a warning on a successful Chat action. If a single save crosses several thresholds, show the highest one reached. Keep the save and confirmation policy unchanged.
3. **Recurring dates and overdue items (Task 3).** Clamp a monthly day to the last day of a shorter month and retain the original day for later months. An annual February 29 occurrence uses February 28 outside leap years. Keep each missed expense occurrence pending and include it in affordability until resolved. Prefill the actual payment or receipt date with today and allow edits. Changing the amount during settlement applies to that occurrence.
4. **Reminder actions and linked records (Tasks 3–5).** Each due occurrence has a unique key and stored result. A stale reminder opens the current details for review. Archiving its account or category leaves it visible and blocks posting until it is reassigned or the reference is restored. Decide how deletion or category moves should update schedules before adding their references. Proposed rule for a deleted linked ledger entry is to keep the occurrence resolved and offer any reopen action explicitly.
5. **Reminder timing (Task 5).** Start with an inexact local due-day reminder at 09:00. Let Upcoming show and resolve the same items when notification permission is denied. Check the final Android scheduling dependency and manifest before this task.
6. **Affordability (Task 6).** Subtract unpaid expense occurrences due through the last local day of the current month, including overdue expenses. Leave expected income out until posted. Category limits are targets and do not reserve cash. Preserve the existing treatment of manually posted transactions. Show missing balance, bill, and purchase conversions separately and withhold a definitive safe-to-spend verdict when the calculation is incomplete.

## Task 1 — Budget limit storage and monthly status

**Depends on** The confirmed rollover and expense-date conversion in decision 1 and the approved warning thresholds in decision 2.

**Category lifecycle** Archive keeps the category's budget history and stops it from receiving new budget activity while archived. When deleting or moving a category, explain the effect on both its entries and its limit. Keep the destination category's limit by default. Combining the two limits requires an explicit choice. Task 1 preserves budget history on archive and rejects new limit writes for archived categories. Deleting or moving entries from a deleted category leaves the destination limit in place. Undo restores the deleted category and all of its limit versions, including removals. The confirmation controls belong with the budget UI in Task 2.

**Files** Add `lib/features/budgets/budget_limit_service.dart`, `test/features/budgets/budget_limit_service_test.dart`, and `test/features/budgets/budget_limit_migration_test.dart`. Extend `lib/data/db/tables.dart` and `lib/data/db/app_database.dart`, regenerate `app_database.g.dart`, and extend the schema history under `drift_schemas/` and `test/agent/chat/schema/`. Extend `lib/features/ledger/ledger_service.dart` for budget-currency spending and keep the existing main-currency `spending` API.

**Interfaces**

- Reuse the category summary query behind `LedgerService.spending(DateTime from, DateTime to, {int? accountId, int? categoryId})` and retain this API for Cash flow. For budget usage, pass the expense's local calendar date to `FxService.rateForDay(String from, String to, String day)` and use `CategorySpend.unconvertedCount` for exclusions. A different snapshot previously assigned to the transaction for Cash flow is independent of this calculation.
- `BudgetLimitService(AppDatabase db, LedgerService ledger, FxService fx, {DateTime Function()? clock})`.
- `Future<void> setLimit(int categoryId, DateTime month, Money amount)` and `Future<void> removeLimit(int categoryId, DateTime month)`. Normalize the month to its first local day and accept writes for the current local month from the injected clock.
- `Future<List<BudgetStatus>> status(DateTime month)` and `Stream<List<BudgetStatus>> watchStatus(DateTime month)`. Each result identifies the category, effective limit, known spend in the limit currency, unconverted count, nullable percentage, and nullable highest reached threshold. A configured category with no expenses has zero spending.
- Use a unique category and change-month key. Resolve the most recent version on or before the requested month, including months when the app was closed. A current-month edit cannot change a previous month's result. Removal records an explicit no-limit version from the current month so an old limit does not reappear on rollover. A read or watch uses a consistent database snapshot and leaves the ledger untouched.

- [x] Write a populated v6 → v7 migration test that preserves accounts, categories, transactions, settings, FX snapshots, and chat records, passes the foreign-key check, and starts with empty budget storage. Use the checked-in v6 snapshot. Retain older upgrade coverage.
- [x] Write service tests for valid set/update/remove, rejection of income or inactive categories and nonpositive amounts, rollover after one or more missed months, a current-month edit preserving past limits, and zero spending on rollover. Check local month boundaries and that transfers and income contribute zero.
- [x] Test a ¥100 limit just below and at ¥50, ¥80, and ¥100. Verify that same-currency spending works offline without FX and a main-currency change leaves the budget currency intact. Test two PKR expenses on dates with different rates in the same CNY budget, an exact-day quote missing even though an earlier quote exists, and watcher refresh when the required quote arrives.
- [x] Run the two focused test files and show the intended failures before implementing.
- [x] Add the storage migration and status service. Rerun the focused tests, then the full suite and analyzer. Suggested commit `feat: budget limit storage and monthly status`.

**Task 1 verification** The populated v6 migration first failed with expected schema 7 and actual schema 6. The service test separately failed to compile because the service was absent. After implementation, both budget files and the older migration regressions passed (14 tests). The full suite passed (425 tests, one opt-in live evaluation skipped), and the analyzer reported no issues.

**Status and storage** Percentages are decimal values truncated to two places so the displayed value cannot cross a threshold early. Missing rates leave both percentage and threshold unset. The v7 migration adds only the budget table. Cash flow and History continue to use each entry's stored snapshot day.

## Task 2 — Budget controls and Spending progress

**Depends on** Task 1 and the approved layout below. Extend the Money section in `lib/features/settings/settings_screen.dart` and expense rows in `lib/features/spending/spending_screen.dart`. Use the shared service and store global threshold settings through `Settings`. Keep the pinned month controls and existing category drill-down. Label limit progress separately from share of spending and preserve the Income view.

**Approved decisions**

- Settings → Money → Budget limits lists the current month's active expense categories. Each category opens a limit editor with amount, currency, Save, and Remove limit when configured. New limits default to the main currency. Existing limits retain their currency when opened.
- One Warning levels editor saves all three values in one Settings row, 'budgetWarningThresholds'. The defaults are 50%, 80%, and 100%. Save requires three strictly increasing whole percentages from 1 through 100. Current levels apply to all displayed months immediately. Limits and spending remain tied to the selected month.
- Spending keeps its existing share of monthly spending bar. A separate Budget line uses the limit currency and shows amounts counted when FX is incomplete, plus the excluded-entry count. Percentage, threshold and progress fill are absent until complete. Above 100%, show the actual percentage with a full bar.
- Append configured active categories without expenses after the spending rows. Keep Add expense in an empty month. Past months are read-only and retain archived budget history. Current-month archived budget-only rows remain hidden. Preserve pinned controls, category drill-down and the Income view.
- Archive keeps existing entries and budget history. Delete or move explains the loss of source limit history even with zero entries or a previously removed current limit. The destination keeps its limit and Undo restores the source history and any moved entries. Combining limits is deferred. Save-time feedback and Chat warnings belong to Task 7.

- [x] Write widget tests for setting and removing a limit, threshold validation, zero-spend and missing-rate display, monthly rollover and preserved history, and unaffected Income rows. Show red, implement, rerun focused and full checks. Suggested commit `feat: budget limits in cash flow and settings`.

**Task 2 verification** Eight new widget checks initially failed on the missing Settings controls, missing Spending budget display and missing archive/delete/move history copy. They passed after implementation. The focused budget, Settings and Spending run passed 48 tests. The full suite passed 433 tests with one opt-in live evaluation skipped. The analyzer reported no issues.

## Task 3 — Upcoming storage, recurrence, and settlement

**Depends on** Decisions 3 and 4. Add `lib/features/upcoming/upcoming_service.dart` and `test/features/upcoming/upcoming_service_test.dart`, with an additive schema bump and populated upgrade test. Separate the recurring rule from its due occurrences. Use a unique rule/date key and stable occurrence ID. Store pending, posted, or skipped state and the posted transaction ID. Use the existing `TransactionDraft`, `validateDraft`, `addExpense`, and `addIncome` inside the same database transaction as settlement. Recheck the occurrence before posting. A repeated settle returns the recorded result and cannot recreate a transaction.

- [ ] Write failing tests for weekly and monthly rules, the 31st, leap years, missed occurrences, same-day concurrent actions, retry after a commit, skip, stale actions, and rollback after invalid ledger data. Check that schedule creation leaves balances alone.
- [ ] Implement, rerun the focused and full checks. Suggested commit `feat: upcoming recurrence and settlement`.

## Task 4 — Upcoming screen and entry-form handoff

**Depends on** Task 3 and a reviewed layout. Add `lib/features/upcoming/upcoming_screen.dart` and `test/features/upcoming/upcoming_screen_test.dart`. Keep the existing `/upcoming` route in `lib/app/router.dart` and replace the placeholder. Reuse `TabHeader`, `AddEntryScaffold`, and `EntryDraft`. Extend `lib/features/entry/entry_form_screen.dart` with an explicit settlement save path that calls the Upcoming service. Normal entry-form saves keep their current behavior.

- [ ] Write failing widget tests for adding and editing a rule, sorting and grouping overdue and upcoming occurrences, Paid/Received, Change amount, Skip, and cancellation. Check that the next occurrence retains its rule and that archived references produce an actionable error. Implement and run focused and full checks. Suggested commit `feat: upcoming screen and payment flow`.

## Task 5 — Android due-day reminders

**Depends on** Tasks 3 and 4 and a verified Android integration choice. Add `lib/features/upcoming/upcoming_reminders.dart` with an injectable scheduling interface and fake in tests. Update the Android manifest, dependencies, and startup/route handling as needed. Provide the notification channel and request permission in context. Handle cold and running app starts, replace reminders after schedule edits, and reconcile after restart, reboot, and local-time changes. Notification actions identify the occurrence and open or confirm its current action through the same settlement path.

- [ ] Write failing tests for denied permission, rescheduling, stale actions, and cold-start routing with a fake. Implement and run focused and full checks. Verify delivery, denial, app restart, and duplicate taps on Android. Suggested commit `feat: upcoming reminders on android`.

## Task 6 — Shared affordability and Chat header

**Depends on** Task 3 and decision 6. Add `lib/features/upcoming/affordability_service.dart` and `test/features/upcoming/affordability_service_test.dart`. Reuse the active-account baseline from `get_affordability` and the latest FX snapshot. The shared result supplies the balance, due deductions, amount available through month-end, optional purchase difference, and reasons the result is incomplete. Wire `lib/features/agent/tools/read_tools.dart`, `lib/features/agent/chat/chat_cards.dart`, and `lib/features/agent/chat/chat_screen.dart` to it. Follow the Plan 2 handoff for the Chat balance and “You can spend” summary. Preserve the tested reading-position and keyboard behavior.

- [ ] Write failing tests for a ¥1,000 balance and ¥250 due, paying at ¥250 versus skipping, overdue versus next-month items, expected income, missing rates, and header/tool parity. Implement and run focused and full checks. Suggested commit `feat: month-end affordability and chat summary`.

## Task 7 — Agent budget and Upcoming tools, warning feedback, and rollout

**Depends on** Tasks 1–6. Register feature modules in `lib/app/providers.dart` through the existing `ToolRegistry`. Expose `get_budget_status`, `set_budget_limit`, `remove_budget_limit`, `get_upcoming`, `add_upcoming_item`, `update_upcoming_item`, `delete_upcoming_item`, `mark_upcoming_paid`, and `skip_upcoming`. Validate and confirm writes through the existing tool framework. Route all writes to the services. Make the assistant use app-calculated amounts and warnings, and update the unavailable-feature copy in `lib/features/agent/agent/system_prompt.dart` while keeping Plan 4 boundaries. Reuse the crossing result for successful manual and agent saves.

- [ ] Write failing agent tests for exact tool values, confirmation and revalidation, retry-safe settlement, and warning feedback after auto-save and Confirm. Verify Goals and debt requests retain their current response.
- [ ] Run focused and full checks. Update the design to reflect the shipped behavior and verify a signed in-place Android upgrade with existing data, notification actions, and matching Chat/Cash flow figures. Suggested commit `feat: agent tools for limits and upcoming`. Record the phone check when Rao confirms it.
