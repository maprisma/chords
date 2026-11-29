/// The Ask AI rule shared by all of Uwe's apps: Ask AI is three-state.
///
/// - `ai_enabled` absent or `null`: automatic, Ask AI is on while at least one AI agent or local
///   LLM is ready (signed in / running), off while none is.
/// - `ai_enabled` `true` / `false`: only when the user switched it in Settings › AI; then it stays
///   so, whatever is installed.
/// - `ai_token_hint` (default `true`): the closable hint on the Ask AI page that answers use the
///   agent's tokens; closing it or switching it off in Settings writes `false`.
library;

/// The settings keys and their defaults (`null` = automatic).
const aiSettingDefaults = <String, Object?>{'ai_enabled': null, 'ai_token_hint': true};

/// Whether [value] is valid for the AI setting [key] (`ai_enabled`: null or a bool;
/// `ai_token_hint`: a bool). Unknown keys are not AI settings (false).
bool validAiSetting(String key, Object? value) => switch (key) {
  'ai_enabled' => value == null || value is bool,
  'ai_token_hint' => value is bool,
  _ => false,
};

/// Whether Ask AI is on: the user's explicit choice ([setting] `true`/`false`), else (automatic:
/// null, missing, or a broken value) whether any helper in [readyHelpers] is ready.
bool aiEffective(Object? setting, Iterable<Object?> readyHelpers) =>
    setting is bool ? setting : readyHelpers.isNotEmpty;

/// The ids of the ready helpers in `helperStates` / `ChordsAi.listHelpers` output
/// (`signed_in == true`), in their order.
List<String> readyHelperIds(Iterable<Map<String, dynamic>> states) => [
  for (final s in states)
    if (s['signed_in'] == true && s['id'] is String) s['id'] as String,
];
