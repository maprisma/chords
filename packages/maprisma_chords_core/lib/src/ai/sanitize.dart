/// Text that goes to or comes from the AI helper (adapted from Maprisma Price Watch's
/// `sanitize.dart`): invisible characters dropped, one line, bounded; data framed with
/// a per-prompt random tag that untrusted input cannot close. The frame is a hint to the
/// helper, never a security boundary: every answer is checked against a closed schema
/// in `prompts.dart` and applied only after the user's click.
library;

import 'dart:math';

/// Characters a reader cannot see that can carry hidden text (zero width, bidi controls, tags).
String dropInvisible(String s) => s.replaceAll(_invisible, '');

final _invisible = RegExp(
  r'[\u00ad\u034f\u061c\u115f\u1160\u17b4\u17b5\u180e\u200b-\u200f\u202a-\u202e\u2060-\u2064\u2066-\u206f\u3164\ufeff\uffa0\u{e0000}-\u{e007f}]',
  unicode: true,
);

final _controls = RegExp(r'[\x00-\x1f\x7f]+');

/// [v] as one line of at most [max] characters (no control or invisible characters;
/// `''` when [v] is not a string).
String clipLine(Object? v, int max) {
  if (v is! String) return '';
  final s = dropInvisible(v)
      .replaceAll(_controls, ' ')
      .replaceAll(RegExp(r'\s{2,}'), ' ')
      .trim();
  return s.length > max ? s.substring(0, max).trimRight() : s;
}

final _random = Random.secure();

/// A random tag untrusted data cannot predict in advance.
String frameTag() =>
    'data-${List.generate(8, (_) => _random.nextInt(36).toRadixString(36)).join()}';

/// Wraps [text] inside `<tag> ... </tag>`; any occurrence of [tag] inside [text]
/// is neutralized first.
String frame(String text, String tag) =>
    '<$tag>\n${text.replaceAll(tag, '[tag]')}\n</$tag>';
