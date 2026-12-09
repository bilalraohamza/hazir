import 'dart:math' as math;

import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../features/agent/chat/chat_screen.dart';
import '../features/entry/entry_form_screen.dart';
import '../features/history/all_entries_screen.dart';
import '../features/settings/assistant_settings_screen.dart';
import '../features/settings/settings_screen.dart';
import '../features/spending/spending_screen.dart';
import '../features/upcoming/upcoming_screen.dart';
import '../features/wealth/account_history_screen.dart';
import '../features/wealth/wealth_screen.dart';
import '../ui/theme/app_colors.dart';
import '../ui/widgets/placeholder_tab.dart';

const _chatPath = '/chat';
const _wealthPath = '/wealth';
const _cashFlowPath = '/cashflow';
const _goalsPath = '/goals';
const _upcomingPath = '/upcoming';

const _tabs = [
  (
    path: _chatPath,
    label: 'Chat',
    icon: PhosphorIconsDuotone.chatCircleText,
    screen: ChatScreen(),
  ),
  (
    path: _wealthPath,
    label: 'Wealth',
    icon: PhosphorIconsDuotone.wallet,
    screen: WealthScreen(),
  ),
  (
    path: _cashFlowPath,
    label: 'Cash flow',
    icon: PhosphorIconsDuotone.chartPieSlice,
    screen: SpendingScreen(),
  ),
  (
    path: _goalsPath,
    label: 'Goals',
    icon: PhosphorIconsDuotone.flagBanner,
    screen: PlaceholderTab(
      'Goals',
      message: 'Save toward things like a laptop or a trip home. Coming in a later update.',
    ),
  ),
  (
    path: _upcomingPath,
    label: 'Upcoming',
    icon: PhosphorIconsDuotone.calendarDots,
    screen: UpcomingScreen(),
  ),
];

GoRouter buildRouter() => GoRouter(
  initialLocation: _chatPath,
  routes: [
    StatefulShellRoute.indexedStack(
      branches: [
        for (final tab in _tabs)
          StatefulShellBranch(
            routes: [GoRoute(path: tab.path, builder: (_, _) => tab.screen)],
          ),
      ],
      builder: (context, _, shell) => Scaffold(
        // With the bar mounted, Scaffold reserves the larger of the keyboard
        // inset and the bar's full height, then consumes the inset for the body.
        body: shell,
        bottomNavigationBar: _TabBar(
          shell,
          keyboardAware: shell.currentIndex == 0,
        ),
      ),
    ),
    GoRoute(
      path: '/account/:id',
      builder: (_, state) {
        final id = int.tryParse(state.pathParameters['id'] ?? '');
        return AccountHistoryScreen(key: ValueKey(id), accountId: id ?? -1);
      },
    ),
    GoRoute(
      path: '/spending',
      redirect: (_, state) => state.uri.replace(path: _cashFlowPath).toString(),
    ),
    GoRoute(
      path: '/entries',
      builder: (_, state) {
        final preset = state.uri.queryParameters['month'];
        final month =
            preset != null &&
                RegExp(r'^\d{4}-(0[1-9]|1[0-2])$').hasMatch(preset)
            ? DateTime.tryParse('$preset-01')
            : null;
        return AllEntriesScreen(key: ValueKey(month), initialMonth: month);
      },
    ),
    GoRoute(path: '/settings', builder: (_, _) => const SettingsScreen()),
    GoRoute(
      path: '/assistant-settings',
      builder: (_, _) => const AssistantSettingsScreen(),
    ),
    GoRoute(
      path: '/entry',
      builder: (_, state) {
        final kind = state.uri.queryParameters['kind'];
        final edit = int.tryParse(state.uri.queryParameters['edit'] ?? '');
        final draft = state.extra;
        return EntryFormScreen(
          key: ValueKey((kind, edit)),
          editTransactionId: edit,
          returnBudgetResult:
              state.uri.queryParameters['budget_result'] == 'true',
          initial: draft is EntryDraft ? draft : null,
          initialKind: kind == 'income' || kind == 'transfer'
              ? kind!
              : 'expense',
        );
      },
    ),
  ],
);

class _TabBar extends StatelessWidget {
  const _TabBar(this.shell, {required this.keyboardAware});
  final StatefulNavigationShell shell;
  final bool keyboardAware;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final c = theme.extension<AppColors>()!;
    final bar = Material(
      color: c.ground,
      shape: Border(top: BorderSide(color: c.rule)),
      child: SafeArea(
        top: false,
        maintainBottomViewPadding: keyboardAware,
        child: Row(
          children: [
            for (final (index, tab) in _tabs.indexed)
              Expanded(
                child: Builder(
                  builder: (context) {
                    final active = shell.currentIndex == index;
                    final iconColor = active ? c.onBrass : c.muted;
                    return Semantics(
                      button: true,
                      selected: active,
                      child: InkWell(
                        onTap: () => shell.goBranch(index),
                        overlayColor: WidgetStatePropertyAll(
                          c.ink.withValues(alpha: .08),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 54,
                                height: 32,
                                alignment: Alignment.center,
                                decoration: ShapeDecoration(
                                  color: active ? c.brass : null,
                                  shape: const StadiumBorder(),
                                ),
                                child: PhosphorIcon(
                                  tab.icon,
                                  size: 24,
                                  color: iconColor,
                                  duotoneSecondaryColor: iconColor,
                                  duotoneSecondaryOpacity: active ? .3 : .2,
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                tab.label,
                                style: theme.textTheme.labelMedium!.copyWith(
                                  color: active ? c.ink : c.muted,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );

    if (!keyboardAware) return bar;

    final keyboardInset = MediaQuery.viewInsetsOf(context).bottom;
    final covered = keyboardInset > MediaQuery.viewPaddingOf(context).bottom;
    // Clip the part behind the keyboard without changing the bar's layout size.
    return ClipRect(
      clipper: _KeyboardTabClip(keyboardInset),
      child: ExcludeSemantics(
        excluding: covered,
        child: ExcludeFocus(
          excluding: covered,
          child: IgnorePointer(ignoring: covered, child: bar),
        ),
      ),
    );
  }
}

class _KeyboardTabClip extends CustomClipper<Rect> {
  const _KeyboardTabClip(this.inset);

  final double inset;

  @override
  Rect getClip(Size size) =>
      Rect.fromLTWH(0, 0, size.width, math.max(0, size.height - inset));

  @override
  bool shouldReclip(_KeyboardTabClip oldClipper) => inset != oldClipper.inset;
}
