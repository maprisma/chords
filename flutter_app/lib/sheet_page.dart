import 'dart:async';

import 'package:flutter/material.dart';
import 'package:maprisma_ui/window.dart' show EscFallback;

import 'app_look.dart';
import 'chord_diagram.dart';
import 'core_bridge.dart';
import 'labels.dart';
import 'model.dart';
import 'pdf_export.dart';
import 'theme.dart';

/// The open song: a diagram of every chord, then chords over the lyrics (or bars). The toolbar
/// makes it easier (Easy, Capo, Transpose, Reduce); Edit opens the ChordPro text beside a live
/// preview; Ask AI checks the detection or gives tips; Export PDF; Practice.
class SheetPage extends StatefulWidget {
  const SheetPage({super.key, required this.model, required this.settings, required this.onBack, required this.onPractice});
  final ChordsModel model;
  final Map<String, dynamic> settings;
  final VoidCallback onBack, onPractice;
  @override
  State<SheetPage> createState() => _SheetPageState();
}

class _SheetPageState extends State<SheetPage> {
  ChordsModel get model => widget.model;
  final editor = TextEditingController();
  Song? preview;
  Timer? _debounce;
  bool _dirty = false, _wasEditing = false;

  /// The song the editor's text belongs to (another one may be opened meanwhile).
  String? _editingId;

  /// The Ask AI menu: registered so Esc closes it first (it is no route).
  final aiMenu = MenuController();

  NoteNaming get noteNames => namingOf(widget.settings['note_names'] as String?);
  bool get leftHanded => widget.settings['left_handed'] == true;

  @override
  void initState() {
    super.initState();
    model.addListener(_changed);
    EscFallback.menus.add(aiMenu);
    if (model.editing) _startEditing();
  }

  @override
  void dispose() {
    model.removeListener(_changed);
    EscFallback.menus.remove(aiMenu);
    // leaving by the sidebar with the editor open: the draft is saved, after this frame (the
    // tree is locked now and saving updates the pages)
    if (_dirty) {
      _dirty = false;
      final text = editor.text, m = model, id = _editingId;
      WidgetsBinding.instance.addPostFrameCallback((_) => m.saveText(text, id: id));
    }
    _debounce?.cancel();
    editor.dispose();
    super.dispose();
  }

  void _changed() {
    // another song was opened while editing: the draft goes to its own song first
    if (_wasEditing && model.currentId != _editingId) {
      _saveIfDirty();
      _wasEditing = false;
    }
    if (model.editing && !_wasEditing) _startEditing();
    // the editor closed (Back, Esc): what was typed is kept
    if (!model.editing && _wasEditing) {
      _saveIfDirty();
      _wasEditing = false;
    }
  }

  void _startEditing() {
    _wasEditing = true;
    _editingId = model.currentId;
    final b = model.base;
    editor.text = b == null ? '' : ChordPro.write(b.copyWith(timeline: const []));
    preview = b;
    _dirty = false;
  }

  void _saveIfDirty() {
    if (!_dirty) return;
    _dirty = false;
    model.saveText(editor.text, id: _editingId);
  }

  void _edited(String text) {
    _dirty = true;
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () {
      if (mounted) setState(() => preview = ChordPro.parse(text));
    });
  }

  @override
  Widget build(BuildContext context) {
    final b = model.base;
    final sheet = model.sheet;
    if (b == null || sheet == null) return const SizedBox.shrink();
    final e = model.current;
    final o = model.options;
    final facts = [
      if (b.artist.isNotEmpty) b.artist,
      if (sheet.soundingKey != null) trf('Key {0}', [keyName(sheet.soundingKey, noteNames)]),
      if (sheet.capo > 0) trf('Capo {0}', [sheet.capo]),
      if (model.shownTempo != null) trf('{0} BPM', [model.shownTempo!.round()]),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        WindowHeader(
          title: b.title.isNotEmpty ? b.title : (e?.title ?? tr('Untitled')),
          subtitle: facts.isEmpty ? null : facts.join(' · '),
          tr: tr,
          backKey: const ValueKey('sheet-back'),
          // four actions and Back: under the title before they get tight
          wrapBelow: 900,
          onBack: widget.onBack,
          actions: [
            OutlinedButton.icon(
              key: const ValueKey('sheet-edit'),
              onPressed: () => model.editing ? widget.onBack() : model.setEditing(true),
              icon: Icon(model.editing ? Icons.check : Icons.edit_outlined),
              label: Text(model.editing ? tr('Done') : tr('Edit')),
            ),
            _aiMenu(context, b),
            OutlinedButton.icon(key: const ValueKey('sheet-export'), onPressed: () => exportSheet(context, model, widget.settings), icon: const Icon(Icons.picture_as_pdf_outlined), label: Text(tr('Export PDF'))),
            FilledButton.icon(key: const ValueKey('sheet-practice'), onPressed: widget.onPractice, icon: const Icon(Icons.play_arrow), label: Text(tr('Practice'))),
          ],
        ),
        _toolbar(context, sheet, o),
        const Divider(height: 1),
        Expanded(child: model.editing ? _editorView(context) : _sheetView(context, sheet.played)),
      ],
    );
  }

  Widget _aiMenu(BuildContext context, Song b) => MenuAnchor(
    controller: aiMenu,
    builder: (context, controller, _) => OutlinedButton.icon(
      key: const ValueKey('sheet-ai'),
      onPressed: model.askingAi ? null : () => controller.isOpen ? controller.close() : controller.open(),
      icon: model.askingAi ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.auto_awesome_outlined),
      label: Text(tr('Ask AI')),
    ),
    menuChildren: [
      MenuItemButton(key: const ValueKey('ai-tips'), leadingIcon: const Icon(Icons.tips_and_updates_outlined), onPressed: model.askTips, child: Text(tr('Beginner tips and strumming'))),
      MenuItemButton(key: const ValueKey('ai-check'), leadingIcon: const Icon(Icons.fact_check_outlined), onPressed: (b.timeline ?? const []).isEmpty ? null : model.askCheck, child: Text(tr('Check the detected chords'))),
    ],
  );

  Widget _toolbar(BuildContext context, SheetResult sheet, SheetOptions o) {
    final text = Theme.of(context).textTheme;
    Widget stepper(String key, String label, int value, VoidCallback? down, VoidCallback? up, {String? tip}) => Tooltip(
      message: tip ?? '',
      child: Container(
        decoration: BoxDecoration(border: Border.all(color: Theme.of(context).colorScheme.outlineVariant), borderRadius: BorderRadius.circular(cornerSizes(context).control)),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(key: ValueKey('$key-down'), visualDensity: VisualDensity.compact, tooltip: trf('{0} down', [label]), icon: const Icon(Icons.remove, size: 18), onPressed: down),
            Text('$label ${value > 0 && key == 'transpose' ? '+' : ''}$value', key: ValueKey('$key-value'), style: text.bodyMedium?.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
            IconButton(key: ValueKey('$key-up'), visualDensity: VisualDensity.compact, tooltip: trf('{0} up', [label]), icon: const Icon(Icons.add, size: 18), onPressed: up),
          ],
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpace.lg, vertical: AppSpace.sm),
      child: Wrap(
        spacing: AppSpace.sm,
        runSpacing: AppSpace.sm,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Tooltip(
            message: tr('Picks the capo so that only easy open chords are left; the song sounds the same.'),
            child: FilterChip(
              key: const ValueKey('sheet-easy'),
              avatar: const Icon(Icons.auto_fix_high, size: 16),
              label: Text(tr('Easy')),
              selected: o.easy,
              // Easy off: back to the capo there was before (kept while Easy was on)
              onSelected: (v) => model.setOptions(o.copyWith(easy: v)),
            ),
          ),
          stepper('capo', tr('Capo'), sheet.capo, sheet.capo > 0 ? () => model.setOptions(o.copyWith(easy: false, capo: sheet.capo - 1)) : null, sheet.capo < 9 ? () => model.setOptions(o.copyWith(easy: false, capo: sheet.capo + 1)) : null,
              tip: tr('Capo on a fret: the shapes go down, the song sounds the same.')),
          stepper('transpose', tr('Transpose'), o.transpose, o.transpose > -11 ? () => model.setOptions(o.copyWith(transpose: o.transpose - 1)) : null, o.transpose < 11 ? () => model.setOptions(o.copyWith(transpose: o.transpose + 1)) : null,
              tip: tr('Moves the whole song up or down: it sounds higher or lower.')),
          Tooltip(
            message: tr('Plays Cmaj7 as C, Gsus4 as G, Em7 as Em, and drops the bass of slash chords.'),
            child: FilterChip(
              key: const ValueKey('sheet-reduce'),
              avatar: const Icon(Icons.compress, size: 16),
              label: Text(tr('Reduce chords')),
              selected: o.reduce,
              onSelected: (v) => model.setOptions(o.copyWith(reduce: v)),
            ),
          ),
          if (model.hasDetection)
            Tooltip(
              message: tr('Leaves out chords the detection heard only briefly; they are folded into the song’s main chords.'),
              child: FilterChip(
                key: const ValueKey('sheet-main-chords'),
                avatar: const Icon(Icons.filter_list, size: 16),
                label: Text(tr('Main chords only')),
                selected: model.mainChordsOnly,
                onSelected: model.setMainChordsOnly,
              ),
            ),
          if (model.base?.tempo != null) TempoChoice(model: model),
          if (sheet.capo > 0 && sheet.soundingKey != null)
            Text(trf('Capo {0}: you play these shapes, it sounds in {1}.', [sheet.capo, keyName(sheet.soundingKey, noteNames)]), style: text.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ],
      ),
    );
  }

  Widget _diagramRow(BuildContext context, Song played) {
    final chords = played.distinctChords;
    if (chords.isEmpty) return const SizedBox.shrink();
    // the names and the "without the bass" line grow with the desktop's text size
    final lines = MediaQuery.textScalerOf(context).scale(16) * 1.5;
    return LayoutBuilder(
      builder: (context, box) {
        final width = diagramWidth(box.maxWidth);
        return SizedBox(
          key: const ValueKey('diagram-row'),
          height: width * 1.15 + lines * 2 + AppSpace.xs,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: chords.length,
            separatorBuilder: (_, _) => const SizedBox(width: AppSpace.lg),
            itemBuilder: (context, i) => ChordDiagram(key: ValueKey('diagram-${chords[i]}'), chord: chords[i], label: chordName(chords[i], noteNames), width: width, leftHanded: leftHanded),
          ),
        );
      },
    );
  }

  Widget _sheetView(BuildContext context, Song played) => ListView(
    key: const ValueKey('sheet-scroll'),
    padding: const EdgeInsets.all(AppSpace.lg),
    children: [
      _diagramRow(context, played),
      ..._aiCards(context),
      const SizedBox(height: AppSpace.lg),
      SheetText(song: played, noteNames: noteNames),
      SoloTabsView(model: model),
    ],
  );

  List<Widget> _aiCards(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final out = <Widget>[];
    final t = model.tips;
    if (t != null && (t.transitions.isNotEmpty || t.note.isNotEmpty)) {
      out.add(const SizedBox(height: AppSpace.lg));
      out.add(SectionCard(
        key: const ValueKey('tips-card'),
        title: tr('Tips'),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(trf('Strumming: {0}', [t.strumming]), style: text.bodyMedium?.copyWith(fontFamily: monoFont(context))),
            if (t.note.isNotEmpty) ...[const SizedBox(height: AppSpace.xs), Text(t.note, style: text.bodyMedium)],
            for (final s in t.transitions) Padding(padding: const EdgeInsets.only(top: AppSpace.xs), child: Text('• ${chordName(s.from, noteNames)} → ${chordName(s.to, noteNames)}: ${s.tip}', style: text.bodySmall)),
          ],
        ),
      ));
    }
    final c = model.corrections?.corrections;
    if (c != null && c.isNotEmpty) {
      out.add(const SizedBox(height: AppSpace.lg));
      out.add(SectionCard(
        key: const ValueKey('corrections-card'),
        title: trf('The AI suggests {0} corrections', [c.length]),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final x in c.take(12))
              Text('${durationLabel(x.start)}  →  ${chordName(x.chord, noteNames)}${x.reason.isEmpty ? '' : '  · ${x.reason}'}', style: text.bodySmall),
            if (c.length > 12) Text(trf('and {0} more', [c.length - 12]), style: text.bodySmall),
            const SizedBox(height: AppSpace.sm),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: AppSpace.sm,
              children: [
                TextButton(key: const ValueKey('corrections-dismiss'), onPressed: model.dismissCorrections, child: Text(tr('Dismiss'))),
                FilledButton(key: const ValueKey('corrections-apply'), onPressed: model.applyCorrections, child: Text(tr('Apply'))),
              ],
            ),
          ],
        ),
      ));
    }
    return out;
  }

  Widget _editorView(BuildContext context) {
    final p = preview ?? model.base!;
    final played = computeSheet(p, model.options).played;
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, box) {
        final field = Padding(
          padding: const EdgeInsets.all(AppSpace.lg),
          child: TextField(
            key: const ValueKey('chordpro-editor'),
            controller: editor,
            onChanged: _edited,
            autofocus: true,
            expands: true,
            maxLines: null,
            textAlignVertical: TextAlignVertical.top,
            style: TextStyle(fontFamily: monoFont(context), fontSize: 13, height: 1.4),
            decoration: InputDecoration(helperText: tr('ChordPro: {title: …}, [G]chords in the words, {start_of_chorus} … {end_of_chorus}')),
          ),
        );
        final view = ListView(
          key: const ValueKey('chordpro-preview'),
          padding: const EdgeInsets.all(AppSpace.lg),
          children: [_diagramRow(context, played), const SizedBox(height: AppSpace.lg), SheetText(song: played, noteNames: noteNames)],
        );
        if (box.maxWidth < 760) {
          return Column(children: [Expanded(child: field), Divider(height: 1, color: scheme.outlineVariant), Expanded(child: view)]);
        }
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [Expanded(child: field), VerticalDivider(width: 1, color: scheme.outlineVariant), Expanded(child: view)],
        );
      },
    );
  }
}

/// Chords over the lyrics, section by section; lines without words as bars.
class SheetText extends StatelessWidget {
  const SheetText({super.key, required this.song, required this.noteNames, this.current});
  final Song song;
  final NoteNaming noteNames;

  /// A chord to highlight (Practice).
  final Chord? current;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    if (song.sections.isEmpty) {
      return Text(tr('This sheet is empty. Edit it to add chords.'), style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant));
    }
    return Column(
      key: const ValueKey('sheet-text'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final s in song.sections) ...[
          if (s.name.isNotEmpty) Padding(padding: const EdgeInsets.only(top: AppSpace.md, bottom: AppSpace.xs), child: Text(s.name, style: text.titleSmall?.copyWith(color: scheme.primary))),
          for (final block in sheetBlocks(s))
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpace.sm),
              child: switch (block) {
                SongLine l => _line(context, l),
                List<List<Chord>> bars => _bars(context, bars),
                _ => const SizedBox.shrink(),
              },
            ),
          const SizedBox(height: AppSpace.sm),
        ],
      ],
    );
  }

  /// Bars as a lead sheet: four to a row (two when narrow), bar lines between.
  Widget _bars(BuildContext context, List<List<Chord>> bars) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final chordStyle = text.titleMedium?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700);
    final line = BorderSide(color: scheme.outlineVariant, width: 2);
    return LayoutBuilder(
      builder: (context, box) {
        final perRow = barsPerRow(box.maxWidth);
        return Column(
          key: const ValueKey('lead-sheet'),
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var r = 0; r < bars.length; r += perRow)
              Padding(
                padding: const EdgeInsets.only(bottom: AppSpace.xs),
                child: IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (var i = r; i < r + perRow; i++)
                        Expanded(
                          child: i >= bars.length
                              ? const SizedBox.shrink()
                              : Container(
                                  key: ValueKey('bar-$i'),
                                  padding: const EdgeInsets.symmetric(horizontal: AppSpace.sm, vertical: AppSpace.xs),
                                  decoration: BoxDecoration(
                                    border: Border(left: line, right: i == bars.length - 1 || i == r + perRow - 1 ? line : BorderSide.none),
                                  ),
                                  child: Wrap(
                                    spacing: AppSpace.md,
                                    children: [for (final c in bars[i]) Text(chordName(c, noteNames), style: chordStyle)],
                                  ),
                                ),
                        ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _line(BuildContext context, SongLine l) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final chordStyle = text.bodyMedium?.copyWith(color: scheme.primary, fontWeight: FontWeight.w700);
    if (l.comment != null) return Text(l.comment!, style: text.bodyMedium?.copyWith(fontStyle: FontStyle.italic, color: scheme.onSurfaceVariant));
    if (!lineHasLyrics(l)) {
      // bars: one box per chord
      return Wrap(
        spacing: 0,
        runSpacing: AppSpace.xs,
        children: [
          for (final c in l.chords)
            Container(
              constraints: const BoxConstraints(minWidth: 72),
              padding: const EdgeInsets.symmetric(horizontal: AppSpace.sm, vertical: AppSpace.xs),
              decoration: BoxDecoration(border: Border(left: BorderSide(color: scheme.outlineVariant, width: 2))),
              child: Text(chordName(c.chord, noteNames), style: chordStyle),
            ),
          Container(width: 2, height: 24, color: scheme.outlineVariant),
        ],
      );
    }
    // words with the chord that starts on them above
    final pieces = <(String?, String)>[];
    final chords = [...l.chords]..sort((a, b) => a.offset - b.offset);
    var at = 0;
    void words(String part, String? chord) {
      final ws = RegExp(r'\S*\s*').allMatches(part).map((m) => m[0]!).where((w) => w.isNotEmpty).toList();
      if (ws.isEmpty) {
        if (chord != null) pieces.add((chord, ' '));
        return;
      }
      for (var i = 0; i < ws.length; i++) {
        pieces.add((i == 0 ? chord : null, ws[i]));
      }
    }

    if (chords.isEmpty || chords.first.offset > 0) words(l.lyrics.substring(0, chords.isEmpty ? l.lyrics.length : chords.first.offset.clamp(0, l.lyrics.length)), null);
    for (var i = 0; i < chords.length; i++) {
      final from = chords[i].offset.clamp(0, l.lyrics.length);
      final to = i + 1 < chords.length ? chords[i + 1].offset.clamp(from, l.lyrics.length) : l.lyrics.length;
      at = to;
      words(l.lyrics.substring(from, to), chordName(chords[i].chord, noteNames));
    }
    if (at < l.lyrics.length && chords.isNotEmpty) words(l.lyrics.substring(at), null);
    return Wrap(
      children: [
        for (final (chord, word) in pieces)
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(padding: const EdgeInsets.only(right: AppSpace.xs), child: Text(chord ?? ' ', style: chordStyle)),
              Text(word, style: text.bodyLarge),
            ],
          ),
      ],
    );
  }
}

/// Half time / as detected / double time for the beat grid (Practice's beat dots, countdown and
/// strum arrows) and the tempo shown; kept per song.
class TempoChoice extends StatelessWidget {
  const TempoChoice({super.key, required this.model});
  final ChordsModel model;

  @override
  Widget build(BuildContext context) {
    final alts = model.analysis?.tempoAlternatives ?? const <double>[];
    final base = model.base?.tempo;
    String tip(double f, String what) {
      final bpm = base == null ? null : (base * f).round();
      final heard = base != null && alts.any((a) => (a - base * f).abs() < 1.5);
      return bpm == null ? what : (heard ? trf('{0}: {1} BPM (the engine heard this too)', [what, bpm]) : trf('{0}: {1} BPM', [what, bpm]));
    }

    return SegmentedButton<double>(
      key: const ValueKey('tempo-factor'),
      showSelectedIcon: false,
      style: const ButtonStyle(visualDensity: VisualDensity.compact),
      segments: [
        ButtonSegment(value: .5, label: Tooltip(message: tip(.5, tr('Half time')), child: const Text('½×'))),
        ButtonSegment(value: 1.0, label: Tooltip(message: tip(1, tr('As detected')), child: const Text('1×'))),
        ButtonSegment(value: 2.0, label: Tooltip(message: tip(2, tr('Double time')), child: const Text('2×'))),
      ],
      selected: {model.tempoFactor},
      onSelectionChanged: (v) => model.setTempoFactor(v.first),
    );
  }
}

/// Bars in a row of the lead sheet: four, two on a narrow page.
int barsPerRow(double width) => width < 520 ? 2 : 4;

/// A section as blocks: lines with words (or comments) stay lines; runs of chord-only lines
/// become bars. In a grid section (made from a detection) each line is a bar; elsewhere a line
/// of three or more chords is one bar per chord, a shorter one a single bar.
List<Object> sheetBlocks(SongSection s) {
  final out = <Object>[];
  List<List<Chord>>? bars;
  for (final l in s.lines) {
    if (l.isComment || lineHasLyrics(l) || l.chords.isEmpty) {
      bars = null;
      if (l.isComment || lineHasLyrics(l)) out.add(l);
      continue;
    }
    if (bars == null) {
      bars = <List<Chord>>[];
      out.add(bars);
    }
    final chords = [for (final c in l.chords) c.chord];
    if (s.kind == SectionKind.grid || chords.length < 3) {
      bars.add(chords);
    } else {
      bars.addAll([for (final c in chords) [c]]);
    }
  }
  return out;
}

/// The diagram row's diagrams: large enough for beginners (about 1.6× the old 72 px), smaller
/// on a narrow page.
double diagramWidth(double pageWidth) => (pageWidth / 7 - AppSpace.lg).clamp(96.0, 140.0);

/// The detected solos as guitar tab under the chords (monospace, high e on top), played as the
/// sheet is (capo, transpose, Easy).
class SoloTabsView extends StatelessWidget {
  const SoloTabsView({super.key, required this.model});
  final ChordsModel model;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final style = TextStyle(fontFamily: monoFont(context), fontSize: 13, height: 1.25, color: scheme.onSurface);
    return LayoutBuilder(
      builder: (context, box) {
        // as many characters as fit (a monospace character is about 0.6 of the size wide)
        final char = MediaQuery.textScalerOf(context).scale(13) * .62;
        final width = (box.maxWidth / char).floor().clamp(24, 160);
        final tabs = model.soloTabsFor(width: width);
        if (tabs.isEmpty) return const SizedBox.shrink();
        return Column(
          key: const ValueKey('solo-tabs'),
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var i = 0; i < tabs.length; i++) ...[
              Padding(
                padding: const EdgeInsets.only(top: AppSpace.md, bottom: AppSpace.xs),
                child: Text(
                  '${tabs.length == 1 ? tr('Solo') : trf('Solo {0}', [i + 1])} · ${durationLabel(tabs[i].start)}–${durationLabel(tabs[i].end)}',
                  style: text.titleSmall?.copyWith(color: scheme.primary),
                ),
              ),
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SelectableText(tabs[i].lines.join('\n'), key: ValueKey('solo-tab-$i'), style: style),
              ),
            ],
          ],
        );
      },
    );
  }
}
