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
3. **Recurring dates and overdue items (Task 3).** Confirmed: clamp a monthly day to the last day of a shorter month and retain the original day. An annual February 29 occurrence uses February 28 outside leap years and returns to February 29 in leap years. Missed expenses and expected income stay pending until resolved. An edit first catches up through today under the old rule in the same database transaction, then applies the new rule to pending dates starting tomorrow. Today and overdue occurrences keep their original details. One pending occurrence can be edited or reassigned separately. Posted and skipped occurrences stay as recorded. The actual payment or receipt date defaults to today and is editable. Changing the amount while settling applies to that occurrence.
4. **Reminder actions and linked records (Tasks 3–5).** Confirmed: each occurrence has a stable ID, a unique schedule/date key and a recorded result. A stale action prompts review of current details. Archive keeps obligations visible, blocks posting until the reference is active or reassigned, and permits Skip. Hard deletion is blocked while an active schedule or pending occurrence references the account or category. Moving a category's ledger entries leaves its schedules where they are. Resolved history alone allows deletion. Deleting a posted entry keeps the occurrence resolved and retains the original transaction ID. Undo restores the entry under that ID. A retry after delete or Undo returns the original result. Reopening is separate work.
5. **Reminder timing (Task 5).** Reminders are opt-in in Upcoming. Schedule an inexact 09:00 device-local notification on the due day across the rolling window through local day 30, inclusive. Refill once daily on a best-effort basis while enabled, including when Upcoming has never opened. After 09:00, leave the obligation pending and schedule no catch-up notification after an edit, late add, restart, reboot, re-enable, or local-time change. An unchanged Android alarm can still arrive late.
6. **Affordability (Task 6).** Confirmed: subtract unpaid expense occurrences due through the last local day of the current month, including overdue expenses. Leave expected income out until posted. Category limits are targets and do not reserve cash. Preserve the existing treatment of manually posted transactions. Show missing balance, bill, and purchase conversions separately and withhold a definitive safe-to-spend verdict when the calculation is incomplete.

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

**Service and storage** The additive v7 to v8 migration creates Upcoming schedules and occurrences. `createSchedule` and `editSchedule` take a `TransactionDraft` whose date is the first due day. `materializeThrough` fills a bounded local-date range. A schedule is active while it has a next due date to generate. Pending occurrences keep their own amount and references, and protect those references independently of the schedule cursor. Historical IDs remain readable after the related rows are deleted.

- `editOccurrence` can update a pending occurrence's amount, note, account and category while keeping its due-day identity. On rule edits, a retained future date keeps its occurrence ID. An updated pending row gets a new revision so stale actions are rejected. Dates removed by the edit have no actionable occurrence.
- `settle` and `skip` require the occurrence's expected revision and return the stored outcome if already resolved. Settlement commits the ledger entry and outcome together. The first committed action wins. The posting date and actual amount belong to the settlement result.

- [x] Show red for populated migration, schedule creation with unchanged balances, weekly/month-end/leap day rules, catch-up and edit, one-occurrence reassignment, duplicate taps and retry, competing and stale actions, Skip, rollback, archive protections, hard delete, and deletion and Undo of linked records.
- [x] Implement, rerun the focused and full checks. Commit `feat: upcoming recurrence and settlement`.

**Task 3 verification** The migration initially failed with expected schema 8 and actual schema 7. The service test separately failed to compile while the service was absent. All 16 new checks and the older migration and deletion regressions passed (31 focused tests). The full suite passed 449 tests with one opt-in live evaluation skipped. The analyzer reported no issues.

## Task 4 — Upcoming screen and entry-form handoff

**Depends on** Task 3 and a reviewed layout. Add `lib/features/upcoming/upcoming_screen.dart` and `test/features/upcoming/upcoming_screen_test.dart`. Keep the existing `/upcoming` route in `lib/app/router.dart` and replace the placeholder. Reuse `TabHeader`, `AddEntryScaffold`, and `EntryDraft`. Extend `lib/features/entry/entry_form_screen.dart` with an explicit settlement save path that calls the Upcoming service. Normal entry-form saves keep their current behavior.

**Approved layout and editing**

- Keep the existing Upcoming tab route and shared collapsible header and Add layout. Show all unresolved overdue items oldest first, then Today, then tomorrow through the 30th local calendar day after today inclusive. Refresh the window on entry, local midnight and foreground resume. Schedules is visible even when there are no schedules or nothing due in the window. It shows the next due date, including for a distant one-time schedule.
- The empty states are “No upcoming items yet.” and “Nothing due in the next 30 days.” Resolved items appear under collapsed History with their due dates and recorded outcome. For posted items, the actual entry date can also be shown.
- The rule editor explains that changes take effect tomorrow. Today and overdue items can be changed with Edit this item. Reassign allows selecting active references for one pending item. Occurrence edits keep its due date and leave the future rule in place.

**Approved settlement handoff**

- Paid, Received and Change amount open the same prefilled entry form. Change amount focuses Amount. Amount and the actual payment or receipt date are editable. The actual date defaults to today and the due date appears separately. Kind, account, category and note are read-only. To change those occurrence details, use Edit this item or Reassign first.
- Settlement Save calls the service once with the pending occurrence's expected revision. Cancel leaves the occurrence pending. Stale revisions ask for review. An archived reference blocks posting and points to Reassign. Archived items can still be skipped and appear in History. If Skip commits while the form is open, Save shows Skipped and creates no ledger entry. The ordinary entry save flow remains available.
- Stop recurring schedule is outside this task. Decide what happens to already generated future pending items before rollout. Android reminders and affordability remain in Tasks 5 and 6.

- [x] Show the focused widget cases red before implementation. Cover both themes and empty states, the distant one-time schedule, day 30 and day 31, schedule and occurrence editing, all three settlement actions, cancellation, duplicate Save, stale revisions, archive during settlement, archived Skip in History, the separate Skip race, and ordinary entry saves. Rerun focused tests, the full suite and analyzer. Commit `feat: upcoming screen and payment flow`.

**Task 4 verification** All 12 new widget tests failed against the placeholder before implementation and passed after it. The Upcoming, entry form and shell checks passed 56 focused tests. The full suite passed 461 tests with one opt-in live evaluation skipped. The analyzer reported no issues.

## Task 5 — Android due-day reminders

**Depends on** Tasks 3 and 4 and a verified Android integration choice. Add `lib/features/upcoming/upcoming_reminders.dart` with an injectable scheduling interface and fake in tests. Update the Android manifest, dependencies, and startup/route handling as needed. Provide the notification channel and request permission in context. Handle cold and running app starts, replace reminders after schedule edits, and reconcile after restart, reboot, and local-time changes. Notification actions identify the occurrence and open or confirm its current action through the same settlement path.

**Confirmed Android integration**

- Use `flutter_local_notifications` 23.0.4, compile SDK 37 and target SDK 36. Ask for permission from the Upcoming opt-in control and keep Upcoming usable when it is off, denied, or revoked.
- Reconcile with app-owned WorkManager recovery after reboot, app update, and local time or time-zone changes. Foreground and daily refill triggers use the same serialized work chain. Each pass reopens the ledger database and reads the committed state. An edit committed during a pass is picked up by the next pass. Reboot recovery re-registers future alarms even when the plugin cache already contains them.
- Opening the notification shows the current item. Paid or Received and Change amount use the existing settlement form. Skip uses its existing confirmation. Check the occurrence ID and revision before opening an action. Stale or archived items lead to current details as appropriate. Save or confirmed Skip is the point at which the item can resolve.

- [x] Write failing tests for denied permission, rescheduling, stale actions, and cold-start routing with a fake. Implement and run focused and full checks. Verify delivery, denial, app restart, and duplicate taps on Android. Suggested commit `feat: upcoming reminders on android`.

**Verification**

- The scheduling and routing tests failed on the missing Task 5 interfaces before implementation. Afterwards, 24 focused tests and all 473 enabled Flutter tests passed. The opt-in live agent evaluation was skipped. Flutter analyze reported no issues.
- Hazir Dev debug built with compile SDK 37, target SDK 36 and min SDK 24. The merged manifest contains notification and boot permissions, the notification delivery receiver, the app-owned recovery receiver and WorkManager's job service. It has no exact-alarm permission or plugin boot receiver.
- Android emulator denied permission through the system prompt and Upcoming stayed usable. After opt-in, a reboot before 09:00 left the plugin cache intact and re-registered the future alarm in Android. The notification arrived with Hazir still closed. A repeated Paid intent left one form open and closing it kept the bill pending. In a separate reboot after 09:00, recovery completed with zero reminder alarms and zero active reminders.
- Advancing the emulator clock a day and dispatching the now-eligible refill exercised the daily worker and serialized recovery while Hazir stayed closed. Day 31 admission and overlapping passes also have offline regression tests. Natural daily timing and physical-phone delivery remain unverified.

## Task 6 — Shared affordability and Chat header

**Depends on** Task 3 and decision 6. Add `lib/features/upcoming/affordability_service.dart` and `test/features/upcoming/affordability_service_test.dart`. Reuse the active-account baseline from `get_affordability` and the latest FX snapshot. The shared result supplies the balance, due deductions, amount available through month-end, optional purchase difference, and reasons the result is incomplete. Wire `lib/features/agent/tools/read_tools.dart`, `lib/features/agent/chat/chat_cards.dart`, and `lib/features/agent/chat/chat_screen.dart` to it. Follow the Plan 2 handoff for the Chat balance and “You can spend” summary. Preserve the tested reading-position and keyboard behavior.

**Confirmed Task 6 decisions**

- The Chat summary and `get_affordability` use one service. It materializes overdue and current-month expenses through the last local day even with Upcoming unopened or reminders disabled. Pending bills with archived account or category references still count. Account balances, bills, and a hypothetical purchase use one FX snapshot. Settlement moves the deduction from the pending bill into the ledger in one committed state.
- Keep `available` when only the purchase conversion is missing. If a balance or bill conversion is missing, set it to null and return labelled known balance and due subtotals. Provide `available_after` only when all required conversions are complete. Keep complete historical cards and suppress their verdict row when a stored result was partial, including older results with a numeric `available_after`.
- Keep the Chat title and gear. Pin the local date, balance, and month-end result below them with “You can spend … until …”, “Month-end amount unavailable” and its reason, or “Short by … through …”. Keep the summary height stable during loading and refresh. Verify narrow layout with larger text and preserve scroll and keyboard behavior.

- [x] Write failing tests for a ¥1,000 balance and ¥250 due, paying at ¥250 versus skipping, overdue versus next-month items, expected income, missing rates, and header/tool parity. Implement and run focused and full checks. Suggested commit `feat: month-end affordability and chat summary`.

**Verification**

- The initial tool tests missed the ¥250 bill and reported a number from incomplete balances. The initial Chat tests found no pinned summary and rendered a verdict in a stored partial card. The focused affordability, tool, Chat and Budget regression suites then passed all 80 tests. Coverage includes an atomic settlement update, month rollover with Upcoming unopened, both themes at 320 pixels and 180% text, stable loading height, and the existing Chat reading position and keyboard checks.
- The affordability watcher uses a distinct Drift query key so its refresh dependencies do not replace those of the Budget watcher. The full Flutter suite passed 488 tests with the opt-in live agent evaluation skipped. Flutter analyze reported no issues.

## Task 7 — Agent budget and Upcoming tools, warning feedback, and rollout

**Depends on** Tasks 1–6. Register feature modules in `lib/app/providers.dart` through the existing `ToolRegistry`. Expose `get_budget_status`, `set_budget_limit`, `remove_budget_limit`, `get_upcoming`, `add_upcoming_item`, `update_upcoming_item`, `delete_upcoming_item`, `mark_upcoming_paid`, and `skip_upcoming`. Validate and confirm writes through the existing tool framework. Route all writes to the services. Make the assistant use app-calculated amounts and warnings, and update the unavailable-feature copy in `lib/features/agent/agent/system_prompt.dart` while keeping Plan 4 boundaries. Reuse the crossing result for successful manual and agent saves.

- [ ] Write failing agent tests for exact tool values, confirmation and revalidation, retry-safe settlement, and warning feedback after auto-save and Confirm. Verify Goals and debt requests retain their current response.
- [ ] Run focused and full checks. Update the design to reflect the shipped behavior and verify a signed in-place Android upgrade with existing data, notification actions, and matching Chat/Cash flow figures. Suggested commit `feat: agent tools for limits and upcoming`. Record the phone check when Rao confirms it.
