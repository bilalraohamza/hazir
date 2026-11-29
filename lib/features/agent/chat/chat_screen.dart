import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../../app/providers.dart';
import '../../../ui/theme/app_colors.dart';
import '../../../ui/widgets/page_header.dart';
import 'assistant_text.dart';
import 'chat_cards.dart';
import 'chat_repository.dart';

const _examples = [
  'lunch 28 wechat',
  'got 3000 stipend',
  'sent 5000 rupees to Alipay and got 122',
];

final _turnsProvider = StreamProvider.autoDispose(
  (ref) => ref.watch(chatRepositoryProvider).watchTurns(),
);

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({super.key});

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> {
  final _input = TextEditingController();
  final _scroll = ScrollController();

  @override
  void dispose() {
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _showLatest() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || _scroll.offset <= 0) return;
      if (MediaQuery.disableAnimationsOf(context)) {
        _scroll.jumpTo(0);
      } else {
        unawaited(
          _scroll.animateTo(
            0,
            duration: const Duration(milliseconds: 200),
            curve: Curves.easeOut,
          ),
        );
      }
    });
  }

  void _send() {
    final loop = ref.read(agentLoopProvider);
    final text = _input.text;
    if (loop.busy.value || text.trim().isEmpty) return;
    FocusScope.of(context).unfocus();
    unawaited(
      loop.send(
        text,
        onStored: () {
          if (mounted && _input.text == text) _input.clear();
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final loop = ref.watch(agentLoopProvider);
    final turns = ref.watch(_turnsProvider).value ?? const <ChatTurn>[];
    ref.listen(_turnsProvider, (previous, next) {
      final before = previous?.value?.lastOrNull;
      final after = next.value?.lastOrNull;
      final beforeAction = before?.actions.lastOrNull;
      final afterAction = after?.actions.lastOrNull;
      if (before?.user.id != after?.user.id ||
          beforeAction?.id != afterAction?.id ||
          beforeAction?.status != afterAction?.status ||
          before?.replies.length != after?.replies.length) {
        _showLatest();
      }
    });
    return Scaffold(
      appBar: const PageHeader(title: Text('Chat')),
      body: SafeArea(
        top: false,
        child: ValueListenableBuilder<bool>(
          valueListenable: loop.busy,
          builder: (context, busy, _) => Column(
            children: [
              Expanded(
                child: turns.isEmpty && !busy
                    ? _emptyChat(colors)
                    : ListView.builder(
                        controller: _scroll,
                        reverse: true,
                        padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
                        itemCount: turns.length + (busy ? 1 : 0),
                        itemBuilder: (context, index) {
                          if (busy && index == 0) return const _ThinkingLine();
                          final turnIndex =
                              turns.length - 1 - index + (busy ? 1 : 0);
                          final turn = turns[turnIndex];
                          final date = turn.user.createdAt.toLocal();
                          final previous = turnIndex == 0
                              ? null
                              : turns[turnIndex - 1].user.createdAt.toLocal();
                          return _turn(
                            turn,
                            newest: turnIndex == turns.length - 1,
                            busy: busy,
                            showDay:
                                previous == null ||
                                !DateUtils.isSameDay(date, previous),
                          );
                        },
                      ),
              ),
              _composer(colors, busy),
            ],
          ),
        ),
      ),
    );
  }

  Widget _emptyChat(AppColors colors) => LayoutBuilder(
    builder: (context, constraints) => SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: math.max(0, constraints.maxHeight - 40),
        ),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Tell Hazir what you spent, earned or moved. For example: '
                '${_examples.join(', ')}.',
                textAlign: TextAlign.center,
                style: TextStyle(color: colors.muted),
              ),
              const SizedBox(height: 12),
              Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                runSpacing: 6,
                children: [
                  for (final example in _examples)
                    OutlinedButton(
                      style: OutlinedButton.styleFrom(
                        foregroundColor: colors.ink,
                        backgroundColor: colors.surface,
                        minimumSize: const Size(44, 44),
                        side: BorderSide(color: colors.rule, width: .7),
                      ),
                      onPressed: () => _input.value = TextEditingValue(
                        text: example,
                        selection: TextSelection.collapsed(
                          offset: example.length,
                        ),
                      ),
                      child: Text(example),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget _turn(
    ChatTurn turn, {
    required bool newest,
    required bool busy,
    required bool showDay,
  }) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final pending = turn.actions.where(isPendingEntryProposal).length;
    return Padding(
      key: ValueKey(turn.user.id),
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showDay)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                _dayLabel(turn.user.createdAt),
                textAlign: TextAlign.center,
                style: TextStyle(color: colors.muted, fontSize: 12),
              ),
            ),
          Align(
            alignment: Alignment.centerRight,
            child: FractionallySizedBox(
              widthFactor: .8,
              alignment: Alignment.centerRight,
              child: Align(
                alignment: Alignment.centerRight,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: colors.bubble,
                    borderRadius: const BorderRadius.only(
                      topLeft: Radius.circular(18),
                      topRight: Radius.circular(18),
                      bottomLeft: Radius.circular(18),
                      bottomRight: Radius.circular(6),
                    ),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 13,
                      vertical: 9,
                    ),
                    child: Text(
                      turn.user.text,
                      style: TextStyle(color: colors.ink),
                    ),
                  ),
                ),
              ),
            ),
          ),
          for (final reply in turn.replies)
            Padding(
              padding: const EdgeInsets.only(top: 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AssistantText(
                    reply.text,
                    style: TextStyle(color: colors.ink),
                  ),
                  if (reply.noChangesNotice == true)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        'No changes were made in this message.',
                        style: TextStyle(color: colors.muted, fontSize: 12),
                      ),
                    ),
                ],
              ),
            ),
          for (final action in turn.actions)
            if (action.kind != 'error' || action.status != 'cancelled')
              Padding(
                key: ValueKey(action.id),
                padding: const EdgeInsets.only(top: 8),
                child: ChatActionCard(
                  action: action,
                  userText: turn.user.text,
                  newest: newest,
                  busy: busy,
                ),
              ),
          if (pending >= 2)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '$pending entries waiting',
                      style: TextStyle(color: colors.muted),
                    ),
                  ),
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: colors.brass,
                      foregroundColor: colors.onBrass,
                      minimumSize: const Size(44, 44),
                    ),
                    onPressed: busy
                        ? null
                        : () => ref
                              .read(agentLoopProvider)
                              .confirmAll(turn.user.id),
                    child: Text(pending == 2 ? 'Confirm both' : 'Confirm all'),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _composer(AppColors colors, bool busy) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        IconButton(
          tooltip: 'Add entry',
          onPressed: () => context.push<int>('/entry'),
          icon: PhosphorIcon(PhosphorIconsRegular.plus, color: colors.muted),
        ),
        Expanded(
          child: TextField(
            key: const Key('chat-composer'),
            controller: _input,
            enabled: !busy,
            minLines: 1,
            maxLines: 4,
            textInputAction: TextInputAction.newline,
            decoration: InputDecoration(
              hintText: 'What did you spend or earn?',
              hintStyle: TextStyle(color: colors.muted),
              filled: true,
              fillColor: colors.surface,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 14,
                vertical: 11,
              ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
                borderSide: BorderSide(color: colors.rule, width: .7),
              ),
              enabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
                borderSide: BorderSide(color: colors.rule, width: .7),
              ),
              disabledBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
                borderSide: BorderSide(color: colors.rule, width: .7),
              ),
              focusedBorder: OutlineInputBorder(
                borderRadius: BorderRadius.circular(20),
                borderSide: BorderSide(color: colors.muted, width: .7),
              ),
            ),
          ),
        ),
        const SizedBox(width: 6),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _input,
          builder: (context, value, _) => IconButton.filled(
            tooltip: 'Send',
            style: IconButton.styleFrom(
              backgroundColor: colors.brass,
              foregroundColor: colors.onBrass,
              disabledBackgroundColor: colors.rule,
              disabledForegroundColor: colors.muted,
              minimumSize: const Size(44, 44),
            ),
            onPressed: busy || value.text.trim().isEmpty ? null : _send,
            icon: const PhosphorIcon(PhosphorIconsRegular.arrowUp),
          ),
        ),
      ],
    ),
  );
}

String _dayLabel(DateTime time) {
  final date = time.toLocal();
  final now = DateTime.now();
  if (DateUtils.isSameDay(date, now)) return 'Today';
  if (DateUtils.isSameDay(date, DateTime(now.year, now.month, now.day - 1))) {
    return 'Yesterday';
  }
  return DateFormat('EEE d MMM').format(date);
}

class _ThinkingLine extends StatefulWidget {
  const _ThinkingLine();

  @override
  State<_ThinkingLine> createState() => _ThinkingLineState();
}

class _ThinkingLineState extends State<_ThinkingLine>
    with SingleTickerProviderStateMixin {
  late final _animation = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 900),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _animation.reset();
    } else if (!_animation.isAnimating) {
      _animation.repeat();
    }
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).extension<AppColors>()!;
    final reduced = MediaQuery.disableAnimationsOf(context);
    const opacities = [1.0, .55, .25];
    return Semantics(
      label: 'Thinking',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: AnimatedBuilder(
          animation: _animation,
          builder: (_, _) => Row(
            spacing: 5,
            children: [
              for (final (i, alpha) in opacities.indexed)
                Container(
                  key: ValueKey('thinking-dot-$i'),
                  width: 7,
                  height: 7,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: colors.brass.withValues(
                      alpha: reduced
                          ? alpha
                          : alpha *
                                (.87 +
                                    .13 *
                                        math.cos(
                                          2 *
                                              math.pi *
                                              (_animation.value - i / 3),
                                        )),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
