import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:phosphor_flutter/phosphor_flutter.dart';

import '../../../app/providers.dart';
import '../../../ui/theme/app_colors.dart';
import '../../../ui/widgets/deletion_feedback.dart';
import '../../../ui/widgets/page_header.dart';
import 'assistant_text.dart';
import 'assistant_response.dart';
import 'chat_cards.dart';
import 'chat_repository.dart';
import 'chat_scroll_controller.dart';

const _examples = [
  'lunch 28 wechat',
  'got 3000 stipend',
  'sent 5000 rupees to Alipay and got 122',
];

final _turnsProvider = StreamProvider.autoDispose(
  (ref) => ref.watch(chatRepositoryProvider).watchTurns(includeReceipts: true),
);

class ChatScreen extends ConsumerStatefulWidget {
  const ChatScreen({super.key});

  @override
  ConsumerState<ChatScreen> createState() => _ChatScreenState();
}

class _ChatScreenState extends ConsumerState<ChatScreen> {
  final _input = TextEditingController();
  final _scroll = ChatScrollController();
  final _messageList = GlobalKey();

  int? _revealedMessage;
  bool _copied = false;
  Timer? _copiedTimer;

  Future<void> _copy(String text, {required bool isUser}) async {
    await Clipboard.setData(
      ClipboardData(text: isUser ? text : AssistantText.plainText(text)),
    );
    if (!mounted) return;
    _copiedTimer?.cancel();
    setState(() => _copied = true);
    _copiedTimer = Timer(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  Future<void> _delete(ChatMessage message) async {
    final accepted = await showDialog<bool>(
      context: context,
      builder: (context) {
        final colors = Theme.of(context).extension<AppColors>()!;
        return AlertDialog(
          backgroundColor: colors.surface,
          title: const Text('Delete this message?'),
          content: const Text(
            'Only the message is removed from Chat. Your entries and your balances stay as they are.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: deleteButtonStyle(),
              onPressed: () => Navigator.of(context).pop(true),
              child: const Text('Delete'),
            ),
          ],
        );
      },
    );
    if (accepted != true || !mounted) return;
    await ref.read(chatRepositoryProvider).deleteMessage(message.id);
    if (mounted && _revealedMessage == message.id) {
      setState(() => _revealedMessage = null);
    }
  }

  @override
  void dispose() {
    _copiedTimer?.cancel();
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _showLatest() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients || _scroll.offset == 0) return;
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
    if (loop.busy.value || loop.needsCheck || text.trim().isEmpty) return;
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
      final oldActionIds = before?.actions.map((action) => action.id).toSet();
      final oldReplyIds = before?.replies.map((reply) => reply.id).toSet();
      if (before?.user.id != after?.user.id ||
          (after?.actions.any((action) => !oldActionIds!.contains(action.id)) ??
              false) ||
          (after?.replies.any((reply) => !oldReplyIds!.contains(reply.id)) ??
              false)) {
        _scroll.releaseReadingPosition();
        _showLatest();
      }
    });
    return Scaffold(
      appBar: const PageHeader(title: Text('Chat')),
      body: SafeArea(
        top: false,
        child: ValueListenableBuilder<bool>(
          valueListenable: loop.busy,
          builder: (context, busy, _) => LayoutBuilder(
            builder: (context, body) => Column(
              children: [
                ValueListenableBuilder<String?>(
                  valueListenable: loop.feedback,
                  builder: (context, message, _) => message == null
                      ? const SizedBox.shrink()
                      : Row(
                          children: [
                            Expanded(
                              child: Text(
                                message,
                                style: TextStyle(color: colors.ink),
                              ),
                            ),
                            if (loop.needsCheck)
                              TextButton(
                                onPressed: loop.checkStatus,
                                child: const Text('Check status'),
                              )
                            else
                              IconButton(
                                tooltip: 'Dismiss',
                                onPressed: () => loop.feedback.value = null,
                                icon: const PhosphorIcon(
                                  PhosphorIconsRegular.x,
                                ),
                              ),
                          ],
                        ),
                ),
                Expanded(
                  child: _history(
                    turns,
                    colors,
                    busy: busy || loop.needsCheck,
                    thinking: loop.isThinking,
                    bodyHeight: body.maxHeight,
                  ),
                ),
                Stack(
                  clipBehavior: Clip.none,
                  alignment: Alignment.topCenter,
                  children: [
                    _composer(colors, busy || loop.needsCheck),
                    if (_copied)
                      Positioned(
                        top: -4,
                        child: IgnorePointer(
                          child: FractionalTranslation(
                            translation: const Offset(0, -1),
                            child: DecoratedBox(
                              decoration: BoxDecoration(
                                color: colors.surface,
                                border: Border.all(
                                  color: colors.rule,
                                  width: .7,
                                ),
                                borderRadius: BorderRadius.circular(18),
                                boxShadow: [
                                  BoxShadow(
                                    color: colors.ink.withValues(alpha: .14),
                                    blurRadius: 8,
                                    offset: const Offset(0, 2),
                                  ),
                                ],
                              ),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  vertical: 6,
                                  horizontal: 14,
                                ),
                                child: Text(
                                  'Copied',
                                  style: TextStyle(
                                    color: colors.ink,
                                    fontSize: 13,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _history(
    List<ChatTurn> turns,
    AppColors colors, {
    required bool busy,
    required bool thinking,
    required double bodyHeight,
  }) {
    if (turns.isEmpty && !thinking) return _emptyChat(colors);
    return LayoutBuilder(
      builder: (context, available) => OverflowBox(
        // Keep the viewport tall enough to paint beneath the composer.
        // The measured composer height is reserved inside the scroll content.
        alignment: Alignment.topCenter,
        minHeight: bodyHeight,
        maxHeight: bodyHeight,
        child: NotificationListener<UserScrollNotification>(
          onNotification: (notification) {
            if (notification.depth == 0 &&
                notification.direction != ScrollDirection.idle) {
              _scroll.releaseReadingPosition();
            }
            return false;
          },
          child: ChatHistoryList(
            key: _messageList,
            controller: _scroll,
            composerInset: bodyHeight - available.maxHeight,
            childrenDelegate: SliverChildBuilderDelegate((context, index) {
              if (thinking && index == 0) return const _ThinkingLine();
              final turnIndex = turns.length - 1 - index + (thinking ? 1 : 0);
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
                    previous == null || !DateUtils.isSameDay(date, previous),
              );
            }, childCount: turns.length + (thinking ? 1 : 0)),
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
          if (turn.user.deletedAt == null)
            _message(turn.user, colors, newest: newest, busy: busy),
          ..._replies(turn, colors, newest: newest, busy: busy),
          for (final action in distinctReceipts(turn.actions))
            if (action.kind != 'error' || action.status != 'cancelled')
              Padding(
                key: ValueKey(action.id),
                padding: const EdgeInsets.only(top: 8),
                child: ChatActionCard(
                  action: action,
                  liveReceipt: turn.receiptsByAction[action.id],
                  userText: turn.user.deletedAt == null ? turn.user.text : null,
                  newest: newest,
                  busy: busy,
                  onTransactionAction: () {
                    // A changing final receipt can grow at large text sizes.
                    // Keep its actions above the composer when already at
                    // the bottom and there is no sibling card to anchor.
                    if (newest &&
                        turn.actions.length == 1 &&
                        const {
                          'saved',
                          'confirmed',
                          'undone',
                        }.contains(action.status) &&
                        _scroll.hasClients &&
                        _scroll.position.pixels <= 0) {
                      _scroll.releaseReadingPosition();
                      return;
                    }
                    _scroll.holdReadingPosition(_messageList.currentContext, {
                      action.id,
                    });
                  },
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
                        : () {
                            _scroll.holdReadingPosition(
                              _messageList.currentContext,
                              {
                                for (final action in turn.actions)
                                  if (isPendingEntryProposal(action)) action.id,
                              },
                            );
                            unawaited(
                              ref
                                  .read(agentLoopProvider)
                                  .confirmAll(
                                    turn.user.id,
                                    captured: {
                                      for (final action in turn.actions)
                                        if (isPendingEntryProposal(action))
                                          action.id,
                                    },
                                  ),
                            );
                          },
                    child: Text(pending == 2 ? 'Confirm both' : 'Confirm all'),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Iterable<Widget> _replies(
    ChatTurn turn,
    AppColors colors, {
    required bool newest,
    required bool busy,
  }) sync* {
    for (final reply in turn.replies) {
      final text = visibleReply(reply, turn.actions, request: turn.user.text);
      if (text.isEmpty) continue;
      yield Padding(
        padding: const EdgeInsets.only(top: 14),
        child: _message(
          reply,
          colors,
          newest: newest,
          busy: busy,
          displayText: text,
        ),
      );
    }
  }

  Widget _message(
    ChatMessage message,
    AppColors colors, {
    required bool newest,
    required bool busy,
    String? displayText,
  }) {
    final isUser = message.role == 'user';
    final revealed = _revealedMessage == message.id;
    final alignment = isUser ? Alignment.centerRight : Alignment.centerLeft;
    final content = isUser
        ? Align(
            alignment: alignment,
            child: FractionallySizedBox(
              widthFactor: .8,
              alignment: alignment,
              child: Align(
                alignment: alignment,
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
                      message.text,
                      style: TextStyle(color: colors.ink),
                    ),
                  ),
                ),
              ),
            ),
          )
        : AssistantText(
            displayText ?? message.text,
            style: TextStyle(color: colors.ink),
          );
    return TapRegion(
      key: ValueKey('message-${message.id}'),
      onTapOutside: revealed
          ? (_) {
              if (_revealedMessage == message.id) {
                setState(() => _revealedMessage = null);
              }
            }
          : null,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          GestureDetector(
            onTap: newest
                ? null
                : () => setState(() => _revealedMessage = message.id),
            child: content,
          ),
          if (newest || revealed)
            Align(
              alignment: alignment,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _messageButton(
                    'Copy',
                    PhosphorIconsRegular.copy,
                    colors,
                    () => _copy(displayText ?? message.text, isUser: isUser),
                  ),
                  _messageButton(
                    'Delete message',
                    PhosphorIconsRegular.trash,
                    colors,
                    busy ? null : () => _delete(message),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _messageButton(
    String label,
    IconData icon,
    AppColors colors,
    VoidCallback? onPressed,
  ) => IconButton(
    tooltip: label,
    visualDensity: VisualDensity.standard,
    constraints: const BoxConstraints.tightFor(width: 44, height: 44),
    padding: EdgeInsets.zero,
    color: colors.muted,
    onPressed: onPressed,
    icon: PhosphorIcon(icon, size: 19),
  );

  Widget _composer(AppColors colors, bool busy) => Padding(
    padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.end,
      children: [
        Expanded(
          child: ClipRRect(
            borderRadius: BorderRadius.circular(24),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 7, sigmaY: 7),
              child: DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.surface.withValues(
                    alpha: Theme.of(context).brightness == Brightness.dark
                        ? .84
                        : .78,
                  ),
                  borderRadius: BorderRadius.circular(24),
                  border: Border.all(color: colors.rule, width: .7),
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Row(
                    children: [
                      IconButton(
                        tooltip: 'Add entry',
                        onPressed: () => context.push<int>('/entry'),
                        constraints: const BoxConstraints.tightFor(
                          width: 44,
                          height: 44,
                        ),
                        icon: PhosphorIcon(
                          PhosphorIconsRegular.plus,
                          color: colors.muted,
                        ),
                      ),
                      Expanded(
                        child: TextField(
                          key: const Key('chat-composer'),
                          controller: _input,
                          enabled: !busy,
                          keyboardType: TextInputType.multiline,
                          minLines: 1,
                          maxLines: 4,
                          textInputAction: TextInputAction.newline,
                          decoration: InputDecoration(
                            hintText: 'What did you spend or earn?',
                            hintStyle: TextStyle(color: colors.muted),
                            filled: false,
                            contentPadding: const EdgeInsets.fromLTRB(
                              0,
                              11,
                              13,
                              11,
                            ),
                            border: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                            disabledBorder: InputBorder.none,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
        const SizedBox(width: 8),
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: _input,
          builder: (context, value, _) {
            final hasText = value.text.trim().isNotEmpty;
            final emptyFill = Theme.of(context).brightness == Brightness.dark
                ? colors.bubble
                : colors.rule;
            return IconButton.filled(
              tooltip: 'Send',
              style: IconButton.styleFrom(
                backgroundColor: colors.brass,
                foregroundColor: colors.onBrass,
                disabledBackgroundColor: hasText ? colors.brass : emptyFill,
                disabledForegroundColor: hasText
                    ? colors.onBrass
                    : colors.muted,
                fixedSize: const Size(48, 48),
                shape: const CircleBorder(),
              ),
              onPressed: busy || !hasText ? null : _send,
              icon: const PhosphorIcon(PhosphorIconsRegular.arrowUp),
            );
          },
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
  // Three dots pulse in sequence over this cycle.
  static const _pulse = Duration(milliseconds: 900);
  // With animations off, only the row's opacity fades, with no movement.
  static const _fade = Duration(milliseconds: 1200);

  late final _animation = AnimationController(vsync: this);

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = MediaQuery.disableAnimationsOf(context);
    final duration = reduced ? _fade : _pulse;
    if (_animation.duration != duration || !_animation.isAnimating) {
      _animation.duration = duration;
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
    return Semantics(
      label: 'Thinking',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 14),
        child: AnimatedBuilder(
          animation: _animation,
          builder: (_, _) {
            final row = Row(
              spacing: 5,
              children: [
                for (var i = 0; i < 3; i++)
                  Container(
                    key: ValueKey('thinking-dot-$i'),
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: reduced
                          ? colors.brass
                          : colors.brass.withValues(alpha: dotOpacity(i)),
                    ),
                  ),
              ],
            );
            return reduced
                ? Opacity(
                    key: const ValueKey('thinking-fade'),
                    opacity: rowOpacity,
                    child: row,
                  )
                : row;
          },
        ),
      ),
    );
  }

  /// Each dot peaks one third of a cycle after the one before it.
  double dotOpacity(int index) {
    final wave =
        .5 + .5 * math.cos(2 * math.pi * (_animation.value - index / 3));
    return .25 + .75 * wave;
  }

  /// A slow fade of the whole row, between 35% and 100%.
  double get rowOpacity =>
      .35 + .65 * (.5 - .5 * math.cos(2 * math.pi * _animation.value));
}
