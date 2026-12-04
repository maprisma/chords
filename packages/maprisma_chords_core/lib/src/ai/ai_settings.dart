/// The Ask AI rule shared by all of Uwe's apps: Ask AI is three-state.
///
/// - `ai_enabled` absent or `null`: automatic, Ask AI is on while at least one AI agent or local
///   LLM (llama-server, LM Studio, Ollama) is ready (signed in / running), off while none is.
/// - `ai_enabled` `true` / `false`: only when the user switched it in Settings › AI; then it stays
///   so, whatever is installed.
/// - `ai_token_hint` (default `true`): the closable hint on the Ask AI page that answers use the
///   agent's tokens; closing it or switching it off in Settings writes `false`.
library;

import 'package:maprisma_core_kit/ai.dart' show sharedHelperAuto;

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

// --- model servers and agents: one order for every place that lists or picks a helper -------
//
// Chords asks three model servers itself over loopback HTTP: llama-server (`llama:`), LM Studio
// (`lmstudio:`) and Ollama (`ollama:`). None of them, and no AI agent, is promised to keep a
// question on this computer (1.7.9): a loopback listener is no proof of where the model runs (a
// proxy can pass the question on, Ollama can forward to a cloud model). Every send names its
// destination ([modelServerAddress]) with a forwarding warning instead. The ids below only sort
// the helpers into tiers.

/// A `llama:` (llama-server) or `lmstudio:` (LM Studio) helper id: the model-server tier before
/// Ollama. A tier only, never a promise that a question stays on this computer.
bool isLocalHelperId(String id) => id.startsWith('llama:') || id.startsWith('lmstudio:');

/// An `ollama:` helper id: its own tier, after llama-server and LM Studio.
bool isOllamaHelperId(String id) => id.startsWith('ollama:');

/// The loopback port Chords asks a model server at (`llama:` 8080, `lmstudio:` 1234, `ollama:`
/// 11434); null for an AI agent.
int? modelServerPort(String id) =>
    id.startsWith('llama:') ? 8080 : (id.startsWith('lmstudio:') ? 1234 : (id.startsWith('ollama:') ? 11434 : null));

/// Where a model-server question goes ("127.0.0.1:8080" …), shown before every send; null for an
/// AI agent (its own program, which talks to its own provider).
String? modelServerAddress(String id) {
  final port = modelServerPort(id);
  return port == null ? null : '127.0.0.1:$port';
}

/// 0 an AI agent, 1 a local server (llama-server / LM Studio), 2 Ollama: by the id alone.
int helperTier(String id) => isOllamaHelperId(id) ? 2 : (isLocalHelperId(id) ? 1 : 0);

/// The helper states that have a String id, in Automatic's order: AI agents, then llama-server /
/// LM Studio, Ollama last (stable within a tier). [helperStates] lists in this order, and every
/// pick goes through it ([readyHelperIds] → [chooseAskHelper]): the helper list, the window's
/// shown helper, Automatic and the core's choice at the Ask all agree.
List<Map<String, dynamic>> automaticOrder(Iterable<Map<String, dynamic>> states) {
  final tiers = [<Map<String, dynamic>>[], <Map<String, dynamic>>[], <Map<String, dynamic>>[]];
  for (final s in states) {
    final id = s['id'];
    if (id is String) tiers[helperTier(id)].add(s);
  }
  return [...tiers[0], ...tiers[1], ...tiers[2]];
}

/// The ids of the ready helpers in `helperStates` / `ChordsAi.listHelpers` output
/// (`signed_in == true`), in Automatic's order ([automaticOrder]).
List<String> readyHelperIds(Iterable<Map<String, dynamic>> states) => [
  for (final s in automaticOrder(states))
    if (s['signed_in'] == true) s['id'] as String,
];

/// The helper Ask AI asks, from the ids in [ready] (`readyHelperIds`):
///
/// - [appChoice]: the helper chosen in Chords' Settings › AI (or on the Ask AI page); empty or
///   the legacy `"shared"` follow Maprisma Settings.
/// - [sharedChoice]: Maprisma Settings' choice (`maprisma-ai/settings.json`; `"auto"` or empty:
///   automatic).
///
/// A chosen helper that is not ready is never replaced by another one: `use` is then null and
/// `missing` names it (Ask AI stops with "… is not available"). Only automatic picks a helper
/// itself: the first ready one in Automatic's order ([helperTier]: an AI agent, else llama-server /
/// LM Studio, else Ollama; `use` null when none is).
({String? use, String? missing}) chooseAskHelper({
  String? appChoice,
  String? sharedChoice,
  required List<String> ready,
}) {
  final app = appChoice?.trim() ?? '';
  final shared = sharedChoice?.trim() ?? '';
  final chosen = app.isNotEmpty && app != 'shared'
      ? app
      : (shared.isNotEmpty && shared != sharedHelperAuto ? shared : null);
  if (chosen != null) {
    return ready.contains(chosen) ? (use: chosen, missing: null) : (use: null, missing: chosen);
  }
  // Automatic's order whatever order [ready] came in (the same pick everywhere)
  for (var tier = 0; tier < 3; tier++) {
    for (final id in ready) {
      if (helperTier(id) == tier) return (use: id, missing: null);
    }
  }
  return (use: null, missing: null);
}
