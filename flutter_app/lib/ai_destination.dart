// Where an Ask AI question goes, shown at every entry point that sends one (the Ask AI page, the
// Library's quick-add field, the sheet's Ask AI menu): the helper's name, a model server's
// address, and a warning that the helper may pass the question on. Always visible while a helper
// is ready: the token hint setting (Settings › AI) only hides what a question costs, never this.
import 'package:flutter/material.dart';

import 'model.dart';

/// The destination line and the forwarding warning for [model]'s helper in use; nothing while
/// none is ready (the entry point then says why it cannot send).
class AiDestination extends StatelessWidget {
  const AiDestination({super.key, required this.model, required this.keyPrefix, this.icon = true, this.payload = ''});

  final ChordsModel model;

  /// `<keyPrefix>-destination` / `<keyPrefix>-warning` keys of the two lines.
  final String keyPrefix;

  /// A leading icon (off in tight places such as a menu).
  final bool icon;

  /// What goes along from the open song (`<keyPrefix>-payload`, 1.7.12); nothing when empty.
  final String payload;

  @override
  Widget build(BuildContext context) {
    final sendsTo = model.aiSendsTo;
    final warning = model.aiForwardingWarning;
    if (sendsTo == null || warning == null) return const SizedBox.shrink();
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final lines = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(sendsTo, key: ValueKey('$keyPrefix-destination'), style: text.bodySmall?.copyWith(color: scheme.onSurface, fontWeight: FontWeight.w600)),
        Text(warning, key: ValueKey('$keyPrefix-warning'), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
        if (payload.isNotEmpty)
          Text(payload, key: ValueKey('$keyPrefix-payload'), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
      ],
    );
    if (!icon) return lines;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(padding: const EdgeInsets.only(top: 1, right: 6), child: Icon(Icons.send_outlined, size: 15, color: scheme.primary)),
        Expanded(child: lines),
      ],
    );
  }
}
