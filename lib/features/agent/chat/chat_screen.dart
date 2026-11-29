import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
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
                          final newest = index == (busy ? 1 : 0);
                          final turn =
                              turns[turns.length - 1 - index + (busy ? 1 : 0)];
                          return _turn(turn, newest: newest, busy: busy);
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

  Widget _turn(ChatTurn turn, {required bool newest, required bool busy}) {
    final colors = Theme.of(context).extension<AppColors>()!;
    return Padding(
      key: ValueKey(turn.user.id),
      padding: const EdgeInsets.only(bottom: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Align(
            alignment: Alignment.centerRight,
            child: FractionallySizedBox(
              widthFactor: .8,
              alignment: Alignment.centerRight,
              child: Align(
                alignment: Alignment.centerRight,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: colors.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: colors.rule, width: .7),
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
              padding: const EdgeInsets.only(top: 8),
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
    final muted = Theme.of(context).extension<AppColors>()!.muted;
    return Row(
      children: [
        Text('Thinking…', style: TextStyle(color: muted)),
        const SizedBox(width: 8),
        ExcludeSemantics(
          child: AnimatedBuilder(
            animation: _animation,
            builder: (_, _) => Row(
              children: [
                for (var i = 0; i < 3; i++)
                  Container(
                    margin: const EdgeInsets.only(right: 3),
                    width: 4,
                    height: 4,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: muted.withValues(
                        alpha:
                            .35 +
                            .65 *
                                ((1 +
                                        math.cos(
                                          2 *
                                              math.pi *
                                              (_animation.value - i / 3),
                                        )) /
                                    2),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}
