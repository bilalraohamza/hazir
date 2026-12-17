# Hazir (personal budget app): Design

Date: 2026-11-25
Owner: Rao
Status: Approved by Rao on 2026-11-25

## 1. Intent and why

App name: **Hazir** (display name). Internal Flutter project name stays `budget_app`.


Rao is a student living in Wuhan with money in three currencies (CNY, PKR, USD) across several accounts (WeChat, Alipay, bank cards, cash, a Pakistani bank, mobile wallets). He wants one personal app where he tells an AI agent, in plain language, what he spent, earned or moved, and the app keeps an exact record. Screens show where his money is, where it went, what is coming up and how his savings goals are going.

Version one is budgeting only. Later the same app and agent will grow into a personal assistant (todos, plans and more), so the core must be built to extend without a rewrite.

Rao wants it built properly, not as a throwaway: real database, clean architecture, distinctive design.

## 2. Goals, non-goals, anti-goals

Goals (version one)
- Log expenses, income and transfers by chatting, in English, Chinese or Roman Urdu.
- Ask the agent questions about his money and get exact answers ("how much on food this month?", "can I afford a 600 yuan jacket?").
- See balances per account and in total, spending by category and month, savings goals, upcoming expenses and income, monthly category limits, and debts (credit accounts, money he owes, money owed to him).
- Do almost anything in the app through the agent, not only logging.
- Work fully without the agent: every action is also possible by hand.
- Cost nothing to run.

Non-goals (version one)
- Todos, plans, any non-money features.
- Cloud sync, accounts, multiple users.
- Reading payment notifications or bank statements automatically. Rao explicitly does not want notification reading.
- iPhone build (the stack keeps it possible later).
- Investments, stocks, crypto.

Anti-goals (failure even if it technically works)
- A wrong number. Any balance, total or answer that is off is a failure. The AI never computes money.
- Silent changes. Nothing changes a balance without being shown to Rao.
- Generic "AI-made" look (default fonts, purple accents, everything in identical cards).
- App useless when offline or when the free AI model is down.
- Data loss with no way to recover.

## 3. Constraints

- Platform: Android phone now. Must stay portable to iPhone.
- Location: mainland China. Google services (including Google Fonts downloads) and OpenAI/Anthropic APIs are not reachable. Everything the app needs at runtime must work from China without a VPN.
- Budget: free. Free AI model, free exchange-rate API, no server.
- Privacy: all financial data stays on the phone. Only the minimum needed for each agent turn is sent to the AI provider.
- Single user, single device.

## 4. Approaches considered

Framework
- Kotlin + Jetpack Compose: best Android integration, but Android only; its main advantage (reading payment notifications) is not wanted. Rejected.
- Flutter: one codebase for Android now and iPhone later, strong UI control. Chosen.
- React Native (Expo): workable, weaker for polished custom UI and performance. Rejected.

AI provider
- Zhipu GLM Flash models directly: free with no daily cap, reachable in China, supports tool calling, one request at a time. Chosen as default.
- OpenRouter free models: newer models, but 50 requests per day on a free account (1,000 after a one-time 10 USD credit purchase), free models can disappear, access from China is uncertain. Kept as an option in Settings.
- Alibaba Qwen free quota: expires after 90 days. Not used as default.

Agent framework
- LangChain-style framework: adds weight, little benefit for a single tool-calling loop. Rejected.
- Hand-written agent loop with a tool registry. Chosen.

## 5. The stack (decided)

| Layer | Choice |
|---|---|
| App framework | Flutter (Dart) |
| Database | Drift (SQLite), with versioned migrations |
| State management | Riverpod |
| Navigation | go_router |
| Charts | fl_chart |
| HTTP | Dio, calling any OpenAI-compatible chat completions API |
| AI default | Zhipu, newest free GLM Flash model that supports tool calling (verify the current model id at build time) |
| AI optional | OpenRouter or any OpenAI-compatible provider, set in Settings (base URL, key, model id) |
| Exchange rates | open.er-api.com, no key, updated daily, attribution shown in the app |
| Secrets | flutter_secure_storage for API keys |
| Biometric lock | local_auth |
| Local notifications | flutter_local_notifications |
| Fonts | Bricolage Grotesque and Instrument Sans, bundled as asset files (do not use runtime Google Fonts download) |
| Icons | Phosphor (Flutter package), duotone weight |

## 6. Screens

The four tabs are Chat, Wealth, Cash flow, and Plan, in that order. Hazir opens on Chat. The settings gear sits in the tab header. Chat and the main money lists offer a manual entry action.

Wealth, Cash flow, and Plan use the same header. The large title collapses to a compact pinned header with a hairline divider as the user scrolls. Chat keeps a fixed compact header while messages scroll. Cash flow pins the Spending / Income switch and month controls. Plan pins its section switch above the divider.

### Chat

- The fixed header shows the Chat title and settings gear. Rao's messages appear on the right. Assistant replies appear as text and as cards for saved entries, proposals, and results. The composer shows "What did you spend or earn?" and a send button.
- Saved entries offer Undo and Edit. Proposals offer confirmation before changes are applied. Confirm, Edit, Undo and Restore preserve the reading position. New messages, replies, and cards bring the latest content into view. History stays on the phone.
- The composer uses a translucent input pill with a thin outline, a plus inside, a light blur clipped to the pill, and a separate circular Send button. It stays above the keyboard or the tab bar, whichever takes more space. Covered tabs cannot be tapped, and their return does not lift the composer a second time. The latest card clears the composer, and a growing draft preserves the scrolled-back reading position.
- Chat answers affordability questions on demand and shows the balance, pending bills and what is available through month-end in a figures card. A complete deficit shows the shortfall. Missing rates leave incomplete figures labelled and suppress the purchase verdict.
- A Chat-created expense, income or transfer undone from its original creation card keeps a muted, struck-through receipt of the last committed entry and a direct Restore action. Show Restoring… while busy. Restore returns the same card to Saved or Confirmed with Undo and Edit. Older or damaged receipts without a usable snapshot show “Restore unavailable for this entry.” Entries deleted elsewhere stay Deleted. Only the button authorizes restoration. Chat language and provider retries cannot invoke it.
- Transaction proposal cards show live confirmation and Undo status. The conversation keeps useful assistant details and hides redundant confirmation wording when displaying the reply.

### Wealth and account history

- Combined shows worth in the main currency, a currency share bar when rates are available, and account groups by currency. By currency shows a separate total for each currency and the accounts in each group.
- Tapping an account opens its history. The screen shows the current balance and the selected month's Money in and Money out totals in the account's currency. Entries are grouped by local day and load as the user scrolls.
- A transfer row shows the counterparty and the amount on the viewed account's side. Active account histories offer editing and an Add action that prefills the account. Archived account histories stay available for reading. Editing a transfer requires both accounts to be active.
- Changes in worth, the exchange-rate effect, and a worth chart covering 3, 6, or 12 months are planned. Debts and credit-account management are planned for Plan 4.

### Cash flow

- Spending and Income share the selected month. The next-month control is disabled in the current month. Each view shows a converted total and category rows with entry counts and share bars.
- Legacy spending and income without a category appear under a virtual Uncategorized row. Opening or cancelling an edit preserves the original entry. Saving requires an active category of the matching kind.
- Tapping a category opens its entries. Editing requires an active account. Deletion asks for confirmation and offers Undo, including for entries on archived accounts. Income excludes opening balances and transfers between Rao's accounts.
- All entries opens from either view with only the viewed month selected. The old `/spending` route redirects to `/cashflow`.
- Spending shows a labelled Budget line separately from its share bars. A configured active category with no expense appears after the spending rows. Past budget history remains visible for archived categories.

### All entries

- The screen opens directly at `/entries`. It offers Spending, Income, and Transfers views alongside All. Filters cover month, account, and category, and search matches literal text in notes. The list is grouped by local day and loads in pages.
- In, Out, and Net cover the full filtered result. The screen shows which currencies were excluded when rates are unavailable. Entry rows keep their original currency.
- Select all captures the entries that match when it is tapped. Confirmed bulk deletion removes the captured entries together. If one is missing or has stopped matching when the delete is confirmed, the batch is rejected and the selection refreshes. Undo is available for eight seconds after deletion and restores the original entries.

### Plan

- The pinned switch offers Budgets, Upcoming, and Savings goals. The first visit opens Budgets. Returning from another bottom tab restores the last selected section. Back from Plan's Settings, schedule, editor, or settlement screens returns to the section they opened from.
- Budgets shows overall spending and the overall limit above category limits. The month selector opens past months for review. The current view advances at the local month boundary and on resume. A selected past month stays open and read-only. In the current month the shared add button offers All expenses or Category, and a saved limit can be edited or removed from its row. Without an overall limit, show spending and No overall limit. Savings goals shows a placeholder.
- Upcoming shows overdue items, today, and the next 30 local calendar days. Schedules also lists dates outside that window, and History records resolved occurrences. Add schedule uses the same active Expense and Income category tiles, More sheet, and New category action as manual entry.
- Plan opens at `/plan`. Legacy `/goals` and `/upcoming` links go to `/plan?section=savings` and `/plan?section=upcoming` respectively. Open Upcoming in the account review sheet selects Upcoming directly.
- Android reminders open Plan's Upcoming section. While an editor is open, queued taps preserve the draft and deduplicate by occurrence and revision. After the editor closes, Hazir rechecks the occurrence. It reviews current details for stale actions and shows the recorded outcome for a resolved occurrence. Opening a reminder never posts a ledger entry.
- Account-linked goals, per-item reminder settings, and due-date edits on individual occurrences are planned.

### Settings

- Main currency, theme, account and category management, and Assistant settings including the save threshold are available.
- Budget alerts in Money settings edits the three shared warning levels. Interface language, app lock, backups, and export are planned.

## 7. Money rules

- Amounts are stored as integers in the currency's minor unit (fen, paisa, cent). No floating point anywhere in money logic.
- Every account has exactly one currency. Every transaction is stored in its account's original currency and is never rewritten when rates change.
- For display and combined totals, Wealth uses the latest available rates. Cash flow and All entries use the rate snapshot day stored on each entry.
- Main currency is CNY by default and can be changed in Settings; changing it only changes display.
- The app saves daily rate snapshots when available. An entry can use the most recent snapshot on or before its local date. If no applicable rate is available, its original amount stays visible and the converted total identifies the exclusion. The planned Wealth chart and exchange-rate effect will use daily snapshots.
- Starting currencies: CNY, PKR, USD. Any ISO currency can be added.
- Starting accounts (all editable) are WeChat, Alipay, Bank card and Cash (CNY) in CNY, Pakistani bank, Cash (PKR), JazzCash and Easypaisa in PKR, and USD account in USD.

Transactions have three kinds (lending, borrowing and repayments, described under Debts below, are recorded as money moving in or out of an account linked to a debt record, never as spending or income):
- Expense: from one account, one category, optional note.
- Income: into one account, one income category, optional note.
- Transfer: from one account to another. Not counted as spending or income. If currencies differ, both amounts are stored, plus the rate actually used. Rao can give the received amount or a custom rate; the app computes the other. If he gives neither, Chat and manual entry use the latest snapshot on or before the transaction's local day. Chat should identify an automatically supplied rate. A later quote cannot fill that gap. The large-entry policy still uses the latest rate. Unrelated edits retain the recorded amounts. In the editor, changing accounts preserves the received amount, full rate precision and which field drives recalculation while the ordered currency pair stays the same.

Categories
- Expense starter list: Food, Groceries, Transport, Rent, Bills, Shopping, Education, Health, Entertainment, Gifts, Sending home, Other.
- Income starter list: Scholarship/Stipend, From family, Part-time work, Gift, Refund, Other.
- The agent must use an existing category if one fits. If none fits, it asks Rao before creating a new one. Categories can be added, renamed and merged in Settings.

Budget limits
- An overall monthly spending limit and category limits are independent. A posted expense counts toward the overall total and its category total, including in the overall total when it has no category limit or category ID. Income, transfers, and pending Upcoming items are excluded.
- A first overall limit defaults to the main currency and offers a currency picker. Editing opens in the stored currency. The last effective limit and currency carry forward until changed or removed. Only the current month is editable, and earlier months keep their effective limits.
- Convert a foreign expense with the snapshot for its local expense day. Plan and Chat show known spending and excluded counts when quotes are missing and omit the affected percentage, threshold, and amount left. Cash flow keeps category budget lines.
- Warning levels default to 50%, 80%, and 100% and are adjustable together in Settings. A successful expense save, edit, or settlement reports one warning at the highest threshold crossed across complete scopes. If both cross the same highest threshold, the message names both. Backdated warnings name the affected month. Manual saves show immediate feedback and Chat shows it on the successful action card.

Recurring and upcoming items
- An item has an amount, currency, account, category, kind, local due date and repeat rule. A recurring edit applies from tomorrow. Today and prior dates keep the old rule, and missed occurrences stay pending. A monthly repeat retains its original day and clamps on shorter months. An annual February 29 rule uses February 28 in other years.
- Android reminders are opt-in and inexact around 09:00 local on the due day. The app prepares up to 30 days ahead and uses background refill and app-owned recovery. Missed reminder times leave the obligation pending.
- Paid, Received, and Change amount open the settlement form. Save records the payment or receipt once. Confirmed Skip resolves a date without posting. Archived references block payment until reassigned and still allow Skip.
- Cancelling one obligation records Cancelled in History. Stop in Schedules or Chat ends a recurring rule from tomorrow, cancels its generated future pending dates, and preserves today, overdue dates, resolved history, and ledger links. A cancelled date cannot issue a ledger entry through an old notification.

Goals (contributions model, planned for Plan 4)
- Name, target amount and currency, target date.
- Rao puts money toward a goal ("put 500 toward laptop from Alipay"). The money stays in its real account but is marked as reserved for that goal. Reserved money still counts in balances and total worth, but not in "You can spend".
- Money can be released from a goal back to free money. When a goal is reached or deleted, its reserved money is released.
- Progress = reserved amount / target. Monthly amount needed = (target - reserved) / months left. Both calculated by the app.
- An account cannot have more reserved than its balance; the app rejects it.

Debts and credit (planned for Plan 4)
- Credit accounts: an account can be marked as credit (for example Huabei or a credit card). Its balance can go negative. Spending with it is a normal expense; paying it off from another account is a transfer, not spending.
- Personal debts with people, two directions: "I owe" and "owed to me". Each has the person's name (as Rao types it), amount, currency, optional due date and optional note.
- Lending money moves it out of an account and creates an "owed to me" record. It is not spending. Borrowing moves money into an account and creates an "I owe" record. It is not income.
- Repayments can be partial; the record tracks what is left and closes when it reaches zero.
- Due dates of debts appear in Upcoming with the same Paid / Change amount / Skip reminder.
- Wealth shows a Debts section: total owed to Rao, total Rao owes, and each person. Total worth = account balances + owed to me - I owe (credit account balances are already negative).

## 8. The agent

Behavior
- Understands English, Chinese and Roman Urdu, including mixed messages. Always replies in English.
- Never does arithmetic. Every number it states comes from a tool result calculated by the app.
- Asks a follow-up question when something needed is missing or ambiguous (for example which account, which currency, which category), instead of guessing.
- Undo captures the current transaction and its display labels before deleting it. A private versioned snapshot in the action result survives reopening. Restore checks identity, cycle, active references, currencies and category kind before inserting that exact row with the same ID and historical FX. Missing references and ID conflicts block restoration. Unarchive archived references first. Keep a null category if originally null.
- Each operation commits the ledger and action together. Discard the full snapshot after restoration. Preserve purchase positions, action identity and cycle information. No recovery payload is sent to the provider. Check status only reads persisted state. Evaluate real budget recrossings in the entry month and show the highest applicable warning on the successful card.
- Within a Chat turn, reuse recorded entry actions on retry, including pending confirmations. Use the original request to distinguish separate identical purchases. Ask when the count or match is unclear. Changes in wording, formatting, or quotes do not authorize additional entries. Preserve manual edits. Undo, cancellation and deletion require a fresh instruction before recording another entry.
- Save policy (mixed): a clear entry below the large-amount threshold (default 500 CNY equivalent, adjustable) is saved immediately and shown with Undo and Edit. Entries at or above the threshold, all transfers, and anything where the agent had to infer a value are shown as a proposal and saved only when Rao taps Confirm.
- Every write is validated by the app before saving (account exists, amount positive, currency matches account, category exists). Invalid tool calls are rejected with an error the agent can act on. Budget and Upcoming writes require confirmation. The app rebuilds the preview at confirmation and waits for a new approval when the target or effect has changed.

Scope: full parity (decided by Rao)
- The agent can do almost everything the app can do by hand. Every feature exposes tools.
- Excluded from the agent for safety: app lock, API keys and provider settings, backup password, restore from backup. These stay manual in Settings.
- Destructive actions (deleting anything, archiving an account, merging categories, closing a debt early) always need Confirm, regardless of amount.

Tools (version one; each is a function the app exposes to the model)
- Transactions: add_expense, add_income, add_transfer, update_transaction, delete_transaction.
- Accounts: create_account, update_account, archive_account. Credit behavior is planned for Plan 4.
- Categories: create_category (only after Rao agrees), rename_category, merge_categories.
- Limits: set_budget_limit and remove_budget_limit for an explicitly selected overall scope or an expense category. Confirm the scope, effective month, currency, and old and new limits. A changed preview needs a new confirmation. When the model assumes the scope of a set or remove request, Chat asks “All expenses or a specific category?” before offering a confirmation.
- Upcoming: add_upcoming_item, update_upcoming_item, delete_upcoming_item, mark_upcoming_paid, skip_upcoming.
- Planned for Plan 4, Goals tools cover creation, changes, contributions, and release.
- Planned for Plan 4, debt tools cover lending, borrowing, and repayment.
- The agent may change main currency and the large-entry confirmation threshold. Budget warning levels are edited in Settings.
- Read: get_balances, get_spending (by category, period, account), get_entries (filtered search), get_budget_status, get_upcoming, get_affordability (amount, currency), and get_exchange_rate. Goal, debt, and worth-history reads are planned.
- Context helpers: list_accounts, list_categories.

Tool-count risk (builder's call): about 40 tools is a lot for a free model and can lower its accuracy. The builder should measure tool-call accuracy on the test message set; if it drops, group tools by area and send only the relevant group per turn (chosen by a cheap first step), without changing what the agent can do.

Context sent per turn
- System prompt, tool definitions, list of accounts and categories (names, ids, currencies), today's date and main currency, and the last few chat messages. Never the full transaction history.

Provider handling
- OpenAI-compatible client with base URL, model id and key from Settings; default points to Zhipu.
- If the provider fails or there is no internet, the chat shows a clear message and offers the manual entry form with the text Rao typed kept.

Extensibility
- Tools are registered per module. Todos and plans later add their own tables and tools without changing the agent loop.

### Current-instruction authorization (build 2011 follow-up R1)

A provider call supplies a candidate operation. Before a financial entry or executable proposal is recorded, match its family and validated details against the current user instruction. Interpret account names separately from amounts and currency words. Keep scheduled obligations separate from immediate payments and receipts. An amount in a budget or a read request does not authorize posting a purchase.

Only a scoped continuation can use earlier information. Examples include an answer to the immediately preceding budget-scope question, a reference to one completed transaction and the existing account-creation clarification and blocked-account flows. Confirmation operates on the pending card with its existing transactional revalidation. Undo and Restore remain explicit receipt actions.

When a change cannot be matched, leave it out and ask for details. Independently supported operations can proceed. For a spending or entries lookup accompanied by rejected, unrelated calls, refresh the figures through the existing read tools. Keep the purchase-position, retry, policy, privacy and uncertain-outcome checks. Do not merge distinct transactions based on similar descriptions.

For edits and deletions, check the requested description and local date against competing stored records before offering a card. Clarify when more than one record fits. Distinguish a pending obligation from its series. Check recurrence and direction and preserve details outside the requested change. A linked Upcoming move needs the source and destination in the same instruction unless the existing blocked-account flow supplies the source.

A request for instructions covers its coordinated steps. Answer without tools, even if a provider suggests executing one of those steps. A transaction edit must preserve its note unless the user supplies a replacement or explicitly asks to clear it. Check provider-supplied conversion overrides independently of ledger-derived transfer proceeds.

A question may precede a separate explicit logging instruction. Keep the inquiry’s numbers and account names out of the purchase evidence. A missing price still requires clarification.

### Chat currency and new accounts

Chat accepts aliases for the three supported currencies. RMB, yuan, kuai, ¥, ￥, 元 and 块 identify CNY. Pakistani rupees, Rs, Rs. and ₨ identify PKR. US dollars, dollars, US$ and $ identify USD. Match supported tokens case-insensitively, including beside an amount. Explicit foreign context and conflicting evidence require clarification. Keep transfer sides independent. Use a named existing account’s currency for entries when unambiguous. Keep canonical codes and exact integer minor units in the ledger. Never exchange money implicitly to resolve a conflict.

Preserve user-authored text in Chat, including when copying. Interpret a standalone formatted creation instruction separately from the stored text. Quoted examples, translation requests, prohibitions and hypothetical questions give no permission to create an account. Separate the name from the monetary fields before reading numbers or currency words. Ask for a missing name or currency, including on a zero balance. Default to zero only if the opening amount was omitted entirely or explicitly zero. Ask for a missing value when the user mentions an opening balance.

After an original provider response, a clear instruction can supply one validated creation proposal even when the provider refuses, omits a field or contradicts it. No sibling tool is executed on this path. Keep wording correction tool-free and preserve Retry for provider errors. Adjacent answers to the app’s questions can supply missing fields. Prefer clarification to guessing. Direct repeated requests to an existing pending proposal for that name. Require cancellation before proposing changed values. On Confirm recheck the request and stored preview, validate the active account name again, and save the account opening amount and Chat result atomically. Opening a new account creates no income entry.

### Separate purchases and incomplete execution

Use the original user turn to establish the quantity, the price of each item or the combined total, and any named accounts, currencies, categories and dates. For “I bought two separate coffees, 15rmb eavh from Wechat”, the explicit separate purchases and adjacent unit price support two independent ¥15 Food expenses. A spelling similarity alone grants no permission. Ask whether “Two coffees ¥15” means ¥15 each or ¥15 in total before posting. A stated total for a priced group is a consistency check, never another expense.

Allocate identifiable purchases within their turn. Keep each position with its original action preview, including on refreshed confirmation. Apply the ordinary save policy per entry. Retain independent receipts, Edit, Undo and confirmation. Count pending actions as already allocated. Manual edits never free the original position. Cancellation, Undo or external deletion never create a replacement request. Match old previews conservatively without rewriting them.

During the original execution, allow at most one additional request within the round limit for clearly identified outstanding expenses. Offer only add_expense and check each normalized candidate against the outstanding positions again inside the write transaction. With no previous operation require explicit logging intent. Leave unresolved details for the user. Respect questions and stop on interruption or uncertain storage. Never enter financial completion from a wording correction. Report an incomplete count alongside the existing cards when completion falls short. A network interruption still needs explicit Retry.

### Private Chat history and truthful replies

Chat keeps the last eight messages as dialogue with user text intact. Supply follow-up references separately as compact JSON data. Use recorded action state and current transaction values where available. Treat names as untrusted data, escape them and omit stored notes, raw previews and comparison snapshots from action context. The selected provider still receives the user’s messages and the identifiers needed to use tools.

Clean generated assistant text before saving. For existing replies use the same read-time presentation for display, copy and future dialogue. Preserve stored originals, ordinary financial reports, invoice and order references. Hide internal records and empty bubbles. Cards show verified outcomes and retain their existing actions. Repeated receipts for the same creation count once. Different transaction IDs remain distinct. Show unresolved failures separately from successful or pending cards. Keep Check status for uncertain outcomes.

If the assistant claims completion without supporting actions, allow one wording correction with no tools. Reject unsolicited tool calls. Accept a safe clarification question or use “I couldn’t verify a change. Check your entries before trying again.” Only an explicit Retry re-enters the financial loop with its replay protections.

### Confirming financial changes in Chat

- Commit the financial change and the Chat action outcome together. Confirm all processes only the pending entry cards captured at the tap, in independent transactions. Report partial results and stop when the next result cannot be verified. Check status only reads stored state. Keep feedback available even when Chat cannot save an error.
- Revalidate material consequences at confirmation. If they changed or the old preview is incomplete, use the saved arguments to offer a fresh proposal when possible. Require another confirmation. Leave completed conversations intact. Keep comparison data local to the proposal, outside model messages and visible summaries.
- Check a proposed transaction edit before opening and again inside Save. An identical entry restored under the same ID is acceptable. A conflict preserves the draft. Keep editing repeats the same check on Save. Review latest requires permission to replace an unsaved draft. A successful Chat-backed Save includes any budget warning on the completed card.
- A schedule edit shows the number of generated dates updated, removed or created within the affected horizon. Review affected items shows dates and values, including differences from the rule. Confirming a fresh proposal may replace future adjustments. Preserve overdue and current obligations, the one-time rescheduling exception, and resolved history.
- Category deletion identifies the entries affected, current limits, lost source history even after removal of the limit, and the retained destination limit. Recheck membership and history before deletion. Keep manual deletion receipts and Undo. Persistent Restore is limited to reversing Undo on the original Chat creation card. Manual, bulk, account, category and schedule deletions keep their existing behavior.
- Identify a transaction being deleted from the recorded values, including local date and time, category where applicable, note, accounts and signed amounts with currency codes. Show both directions of a transfer. Other proposals show opening balances, changed amounts, currencies, previous and proposed settings and limits, and actual versus scheduled settlement values. Preserve assumption warnings.

## 9. Derived numbers (calculated by the app)

- Account balance includes the opening balance and all movements. The monthly Money in and Money out boxes in Account History use the account's own currency and exclude the opening balance.
- Combined worth converts account balances into the main currency. Plan 4 will add money owed to Rao and subtract money he owes, alongside credit-account balances.
- Spending and Income are period totals that exclude transfers and opening balances. In All entries, transfers affect In, Out, and Net only when an account is selected. The contribution is the movement on that account's side.
- All entries converts each applicable movement at its stored snapshot before summing. In and Out can show the converted portions and list excluded currencies. Net is available when both sides are complete.
- The planned exchange-rate effect will show the change in worth caused by rate changes on non-main-currency balances separately from spending.
- Chat and get_affordability share the main-currency balance of active accounts less overdue and current-month pending expenses, including bills with archived references. They use one latest FX snapshot for balances, bills, and the hypothetical purchase. Expected income counts after receipt. Known subtotals stay visible when a rate is missing, and a definitive difference is withheld. Goals, debt payments, and credit-account treatment are planned for Plan 4.

## 10. Security, privacy, backup

App lock, encrypted backups, and backup restore are planned.

- Optional fingerprint or phone-PIN lock when the app opens (on by default, can be turned off).
- API keys stored with secure storage, never in source code.
- No account numbers stored. Names of people appear only where Rao types them for debts.
- Automatic encrypted backup to phone storage weekly, keeping the last several copies.
- Monthly reminder to copy a backup off the phone.
- Backups are encrypted with a backup password Rao sets once (decided by Rao), so they can be restored on a new phone. The app warns clearly that a forgotten password means backups cannot be opened.
- Manual export of an encrypted backup file and restore from it.
- CSV export of transactions.

## 11. Languages

- Interface: English and Roman Urdu, switchable in Settings. Roman Urdu labels use one consistent spelling style; Rao can correct wording.
- Strings are kept in localization files so more languages can be added.

## 12. Visual design system

Light and dark share the same layout, type, and icons. Theme tokens supply the mode-specific colors.

Color tokens
| Token | Light | Dark |
|---|---|---|
| Ground | #EEF1EC | #0E1613 |
| Surface | #FFFFFF | #17221D |
| Ink (text) | #15201B | #E6ECE7 |
| Muted text | #5E6B64 | #8C9A92 |
| Rule (hairlines, tracks) | #D5DCD6 | #28352F |
| Brass (accent) | #E8B83A | #E8B83A |
| Yuan | #C8463A | #E0705F |
| Rupee | #2F8F5B | #5DBE88 |
| Dollar | #5F8696 | #8FB3C2 |
| Gain | #2F7A4F | #7FD1A0 |
| Warning | #A32D2D | #F09595 |
| Bubble | #D3DDD4 | #24332C |

Color rules
- Brass is used as a fill for actions and selection, with dark ink (#15201B) on top. The deletion Undo bar uses the surface color, a rule border, and a brass Undo button.
- Currency colors show which currency something is in, such as account groups or the share bar.
- Cash flow's Spending and Income summaries use ink for nonzero amounts. Spending detail keeps its signed ink amounts, and Income detail uses gain. Converted equivalents in category detail use muted text.
- Account History and All entries use gain for incoming money and warning for outgoing money. A transfer in All entries without an account filter uses ink. With an account filter or in Account History, the amount is signed and colored for the viewed account's movement. Net uses ink when available.
- All text meets 4.5:1 contrast in both modes.

Type
- Bricolage Grotesque (condensed width, tabular figures) for balances, amounts and large numbers. This is the one bold element of the design.
- Instrument Sans for all other text.
- Both bundled as font assets (OFL licence).
- No all-caps labels, no middle-dot separated metadata.

Icons
- Phosphor duotone. On the active tab, the icon sits on the brass highlight.

Patterns
- Receipt cards for entries; plain-language summaries ("You can spend ¥1,310 until 30 Nov") instead of dashboard labels; accounts grouped by currency.
- Segmented controls keep labels in place as the brass selection moves. Cash flow and All entries keep their summary space while the new view loads.

## 13. Testing priorities

- Unit tests for all money math: minor units, conversion, transfers with custom rates, balances, budget status, affordability, exchange-rate effect.
- Unit tests for agent tool validation, changed proposals, retry-safe settlement, and budget crossings. Migration tests cover populated Plan 2.5 and v8 databases, and rollout checks cover a signed in-place phone upgrade, reminder actions, and matching figures.
- A small test set of real example messages in English, Chinese and Roman Urdu to check the agent's tool calls with the chosen model.

## 14. Left to the builder

- Detailed layouts for planned Goals and later Settings features, within section 12.
- Icon choice per category.
- Launcher icon design (app name is decided: Hazir, Urdu for "present, at your service").
- Animation details, kept minimal.
- Code structure inside the layers.
