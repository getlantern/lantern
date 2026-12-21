import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:lantern/core/models/user_message.dart';

class UserMessageImageCard extends StatelessWidget {
  const UserMessageImageCard({
    required this.message,
    required this.onAction,
    required this.onDismiss,
    super.key,
  });

  final UserMessage message;
  final ValueChanged<UserMessageAction> onAction;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final card = message.card!;
    final theme = Theme.of(context).textTheme;
    final action = message.action;
    final label = message.buttonLabel;
    return Stack(
      children: [
        SafeArea(
          top: false,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Flexible(
                child: SingleChildScrollView(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      LayoutBuilder(
                        builder: (context, constraints) => Image.memory(
                          card.image,
                          cacheWidth: card.width,
                          width: constraints.maxWidth,
                          height: math.min(
                            constraints.maxWidth * card.height / card.width,
                            MediaQuery.sizeOf(context).height * .4,
                          ),
                          fit: BoxFit.cover,
                          excludeFromSemantics: true,
                          errorBuilder: (_, _, _) => const SizedBox.shrink(),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsetsDirectional.fromSTEB(
                          20,
                          16,
                          56,
                          0,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            if (card.overline case final overline?
                                when overline.isNotEmpty) ...[
                              _CardText(overline, theme.labelMedium),
                              const SizedBox(height: 4),
                            ],
                            Semantics(
                              header: true,
                              child: _CardText(card.title, theme.titleLarge),
                            ),
                            const SizedBox(height: 8),
                            _CardText(message.body, theme.bodyMedium),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (action != null && label != null)
                Padding(
                  padding: const EdgeInsets.all(12),
                  child: FilledButton(
                    onPressed: () => onAction(action),
                    child: Text(
                      label,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ),
            ],
          ),
        ),
        PositionedDirectional(
          top: 8,
          end: 8,
          child: IconButton.filledTonal(
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            onPressed: onDismiss,
            icon: const Icon(Icons.close),
          ),
        ),
      ],
    );
  }
}

class _CardText extends StatelessWidget {
  const _CardText(this.text, this.style);
  final String text;
  final TextStyle? style;

  static final _bold = RegExp(r'\*\*([^*]+)\*\*');

  @override
  Widget build(BuildContext context) {
    final spans = <TextSpan>[];
    var start = 0;
    for (final match in _bold.allMatches(text)) {
      spans.add(TextSpan(text: text.substring(start, match.start)));
      spans.add(
        TextSpan(
          text: match[1],
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
      );
      start = match.end;
    }
    spans.add(TextSpan(text: text.substring(start)));
    return Text.rich(TextSpan(children: spans), style: style);
  }
}
