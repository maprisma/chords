import 'dart:async';
import 'dart:math' show max;

import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/scheduler.dart' show Ticker;
import 'package:maprisma_ui/window.dart' show EscFallback;

import 'ai_destination.dart';
import 'app_look.dart';
import 'bass_diagram.dart';
import 'chord_diagram.dart';
import 'core_bridge.dart';
import 'labels.dart';
import 'model.dart';
import 'notes_export.dart';
import 'notes_pdf.dart' show notesInstruments;
import 'pdf_export.dart';
import 'piano_diagram.dart';
import 'suggested_videos_card.dart';
import 'theme.dart';

/// The open song: a diagram of every chord, then chords over the lyrics (or bars). The toolbar
/// makes it easier (Easy, Capo, Transpose, Reduce); Edit opens the ChordPro text beside a live
/// preview; Ask AI checks the detection or gives tips; Export PDF; Practice.
class SheetPage extends StatefulWidget {
  const SheetPage({super.key, required this.model, required this.settings, required this.onBack, required this.onPractice, this.onAskAi});
  final ChordsModel model;
  final Map<String, dynamic> settings;
  final VoidCallback onBack, onPractice;
  final void Function({String? prompt, String? category})? onAskAi;
  @override
  State<SheetPage> createState() => _SheetPageState();
}

class _SheetPageState extends State<SheetPage> with SingleTickerProviderStateMixin {
  ChordsModel get model => widget.model;
  final editor = TextEditingController();
  final _sheetScroll = ScrollController();
  Song? preview;
  Timer? _debounce;
  Ticker? _scrollTicker;
  Duration _lastScrollTick = Duration.zero;
  int _autoScrollSpeed = 1; // 0 = Slow, 1 = Medium, 2 = Fast
  bool _dirty = false, _wasEditing = false;

  static const _scrollSpeedPxPerSec = <double>[18.0, 36.0, 64.0];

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
    _scrollTicker = createTicker(_onAutoScrollTick);
    if (model.editing) _startEditing();
    _syncAutoScrollTicker();
  }

  @override
  void dispose() {
    model.removeListener(_changed);
    EscFallback.menus.remove(aiMenu);
    _scrollTicker?.dispose();
    if (model.sheetAutoScrolling) {
      model.sheetAutoScrolling = false;
    }
    // leaving by the sidebar with the editor open: the draft is saved, after this frame (the
    // tree is locked now and saving updates the pages)
    if (_dirty) {
      _dirty = false;
      final text = editor.text, m = model, id = _editingId;
      WidgetsBinding.instance.addPostFrameCallback((_) => m.saveText(text, id: id));
    }
    _debounce?.cancel();
    _sheetScroll.dispose();
    editor.dispose();
    super.dispose();
  }

  void _syncAutoScrollTicker() {
    final t = _scrollTicker;
    if (t == null) return;
    final want = model.sheetAutoScrolling && !model.editing;
    if (want) {
      if (!t.isActive) {
        _lastScrollTick = Duration.zero;
        t.start();
      }
    } else if (t.isActive) {
      t.stop();
    }
  }

  void _onAutoScrollTick(Duration elapsed) {
    if (!mounted || !model.sheetAutoScrolling || model.editing) {
      _scrollTicker?.stop();
      return;
    }
    final dt = _lastScrollTick == Duration.zero
        ? 0.016
        : ((elapsed - _lastScrollTick).inMicroseconds / 1e6).clamp(0.001, 0.1);
    _lastScrollTick = elapsed;
    if (!_sheetScroll.hasClients) return;
    final pos = _sheetScroll.position;
    if (pos.maxScrollExtent <= 0 || pos.pixels >= pos.maxScrollExtent - 0.5) {
      model.setSheetAutoScrolling(false);
      return;
    }
    final next = (pos.pixels + _scrollSpeedPxPerSec[_autoScrollSpeed] * dt).clamp(0.0, pos.maxScrollExtent);
    _sheetScroll.jumpTo(next);
    if (next >= pos.maxScrollExtent - 0.5) {
      model.setSheetAutoScrolling(false);
    }
  }

  void _stopAutoScroll() {
    if (model.sheetAutoScrolling) model.setSheetAutoScrolling(false);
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
    _syncAutoScrollTicker();
  }

  void _startEditing() {
    _wasEditing = true;
    _editingId = model.currentId;
    final b = model.base;
    editor.text = b == null ? '' : ChordPro.write(b.copyWith(timeline: const []));
    preview = b;
    _dirty = false;
  }

  /// Cancel: the editor closes without the changes made since it opened.
  void _cancelEditing() {
    _dirty = false;
    _debounce?.cancel();
    model.setEditing(false);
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
    final hasNotes = notesInstruments(model).isNotEmpty;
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
          // the actions and Back: under the title before they get tight (Export notes PDF… and
          // the editor's Cancel take room too)
          wrapBelow: 900 + (hasNotes ? 200 : 0) + (model.editing ? 90 : 0),
          onBack: widget.onBack,
          actions: [
            if (model.editing)
              Tooltip(
                message: tr('Close the editor without the changes'),
                child: TextButton(key: const ValueKey('sheet-edit-cancel'), onPressed: _cancelEditing, child: Text(tr('Cancel'))),
              ),
            Tooltip(
              message: model.editing ? tr('Save and close the editor (Esc)') : '',
              child: OutlinedButton.icon(
                key: const ValueKey('sheet-edit'),
                onPressed: () => model.editing ? widget.onBack() : model.setEditing(true),
                icon: Icon(model.editing ? Icons.check : Icons.edit_outlined),
                label: Text(model.editing ? tr('Done') : tr('Edit')),
              ),
            ),
            _aiMenu(context, b),
            OutlinedButton.icon(key: const ValueKey('sheet-export'), onPressed: () => exportSheet(context, model, widget.settings), icon: const Icon(Icons.picture_as_pdf_outlined), label: Text(tr('Export PDF'))),
            if (hasNotes)
              Tooltip(
                message: tr('The notes of one instrument as sheet music (and tab), quantised to the beat'),
                child: OutlinedButton.icon(
                  key: const ValueKey('sheet-export-notes'),
                  onPressed: () => unawaited(chooseNotesInstrument(context, model, widget.settings)),
                  icon: const Icon(Icons.queue_music_outlined),
                  label: Text(tr('Export notes PDF…')),
                ),
              ),
            FilledButton.icon(key: const ValueKey('sheet-practice'), onPressed: widget.onPractice, icon: const Icon(Icons.play_arrow), label: Text(tr('Practice'))),
          ],
        ),
        _toolbar(context, sheet, o),
        const Divider(height: 1),
        Expanded(child: model.editing ? _editorView(context) : _sheetView(context, sheet.played)),
        if (!model.editing && model.previewChord != null)
          _GuitarHandlingPreview(
            key: const ValueKey('chord-preview-panel'),
            chord: model.previewChord!,
            noteNames: noteNames,
            leftHanded: leftHanded,
            capo: sheet.capo,
            a4Hz: model.tunerA4Hz.toDouble(),
            chordMode: model.chordDiagramMode,
            onChordMode: model.setChordDiagramMode,
            onHearChord: (freqs) => unawaited(model.previewChordFreqs(freqs)),
            onClose: () => model.setPreviewChord(null),
            onAskAi: widget.onAskAi == null || !model.aiPossible
                ? null
                : (name) => widget.onAskAi!(
                    category: 'chords',
                    prompt: trf('How do I play {0} easily and switch to it smoothly?', [name]),
                  ),
          ),
      ],
    );
  }

  Widget _aiMenu(BuildContext context, Song b) {
    // the helper the menu's destination box names in this frame (none while it shows none): tips
    // and the chord check are bound to it at the click, so a helper check finishing meanwhile
    // sends nothing instead of asking a helper the menu never named (1.7.10)
    final shown = model.aiSendsTo != null ? model.aiHelperShown : ChordsModel.noHelperShown;
    return MenuAnchor(
      controller: aiMenu,
      builder: (context, controller, _) => Tooltip(
        // Ask AI off: nothing can be sent; the tooltip says where to turn it on
        message: model.aiPossible ? '' : tr('Ask AI is off. Turn it on in Settings › AI.'),
        child: OutlinedButton.icon(
          key: const ValueKey('sheet-ai'),
          onPressed: model.askingAi || !model.aiPossible ? null : () => controller.isOpen ? controller.close() : controller.open(),
          icon: model.askingAi ? const SizedBox.square(dimension: 16, child: CircularProgressIndicator(strokeWidth: 2)) : const Icon(Icons.auto_awesome_outlined),
          label: Text(tr('Ask AI')),
        ),
      ),
      menuChildren: [
        // where tips and the chord check go, with the forwarding warning, before either is clicked
        if (shown.id != null)
          Padding(
            key: const ValueKey('sheet-ai-destination-box'),
            padding: const EdgeInsets.fromLTRB(AppSpace.md, AppSpace.sm, AppSpace.md, AppSpace.xs),
            child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 360), child: AiDestination(model: model, keyPrefix: 'sheet-ai', icon: false, payload: songSendsText())),
          ),
        // tips and the chord check rest while any Ask AI request runs (a song look-up or a coach
        // question too): the helper answers one request at a time
        MenuItemButton(key: const ValueKey('ai-tips'), leadingIcon: const Icon(Icons.tips_and_updates_outlined), onPressed: model.aiBusy ? null : () => unawaited(model.askTips(shown: shown)), child: Text(tr('Beginner tips and strumming'))),
        MenuItemButton(key: const ValueKey('ai-check'), leadingIcon: const Icon(Icons.fact_check_outlined), onPressed: model.aiBusy || (b.timeline ?? const []).isEmpty ? null : () => unawaited(model.askCheck(shown: shown)), child: Text(tr('Check the detected chords'))),
        if (widget.onAskAi != null)
          MenuItemButton(key: const ValueKey('ai-coach'), leadingIcon: const Icon(Icons.auto_awesome), onPressed: () => widget.onAskAi!(category: 'chords'), child: Text(tr('Open Ask AI…'))),
      ],
    );
  }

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
          TimeSignatureChoice(model: model),
          if (!model.editing) ...[
            Tooltip(
              message: tr('Smoothly scroll the sheet hands-free (stops on manual scroll or Esc).'),
              child: FilterChip(
                key: const ValueKey('sheet-autoscroll'),
                avatar: Icon(model.sheetAutoScrolling ? Icons.pause_rounded : Icons.south_rounded, size: 16),
                label: Text(tr('Auto-scroll')),
                selected: model.sheetAutoScrolling,
                onSelected: (v) {
                  model.setSheetAutoScrolling(v);
                  _syncAutoScrollTicker();
                },
              ),
            ),
            Tooltip(
              message: tr('Auto-scroll speed'),
              child: PopupMenuButton<int>(
                key: const ValueKey('sheet-autoscroll-speed'),
                tooltip: '',
                onSelected: (v) => setState(() => _autoScrollSpeed = v),
                itemBuilder: (context) {
                  final labels = [tr('Slow'), tr('Medium'), tr('Fast')];
                  final scheme = Theme.of(context).colorScheme;
                  return [
                    for (var i = 0; i < labels.length; i++)
                      PopupMenuItem<int>(
                        value: i,
                        child: Row(
                          children: [
                            Icon(
                              _autoScrollSpeed == i ? Icons.check : Icons.speed_rounded,
                              size: 16,
                              color: _autoScrollSpeed == i ? scheme.primary : scheme.onSurfaceVariant,
                            ),
                            const SizedBox(width: AppSpace.sm),
                            Text(labels[i]),
                          ],
                        ),
                      ),
                  ];
                },
                child: Chip(
                  avatar: Icon(
                    Icons.speed_rounded,
                    size: 16,
                    color: model.sheetAutoScrolling
                        ? Theme.of(context).colorScheme.primary
                        : Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                  label: Text([tr('Slow'), tr('Medium'), tr('Fast')][_autoScrollSpeed]),
                  visualDensity: VisualDensity.compact,
                ),
              ),
            ),
          ],
          if (sheet.capo > 0 && sheet.soundingKey != null)
            Text(trf('Capo {0}: you play these shapes, it sounds in {1}.', [sheet.capo, keyName(sheet.soundingKey, noteNames)]), style: text.bodySmall?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant)),
        ],
      ),
    );
  }

  void _togglePreview(Chord chord) {
    model.setPreviewChord(model.previewChord == chord ? null : chord);
  }

  Widget _diagramRow(BuildContext context, Song played, {bool interactive = false}) {
    final chords = played.distinctChords;
    if (chords.isEmpty) return const SizedBox.shrink();
    // the names and the "without the bass" line grow with the desktop's text size
    final lines = MediaQuery.textScalerOf(context).scale(16) * 1.5;
    final scheme = Theme.of(context).colorScheme;
    final r = cornerSizes(context).small;
    final isPiano = model.chordDiagramMode == 'piano';
    final isBass = model.chordDiagramMode == 'bass';
    return LayoutBuilder(
      builder: (context, box) {
        final width = diagramWidth(box.maxWidth);
        final pianoW = max(124.0, width * 1.38);
        final rowH = isPiano
            ? (pianoW * 0.44).clamp(32.0, 74.0) + lines * 2 + AppSpace.sm + (interactive ? 14 : 0)
            : width * 1.15 + lines * 2 + AppSpace.sm + (interactive ? 12 : 0);
        return SizedBox(
          key: const ValueKey('diagram-row'),
          height: rowH,
          child: ListView.separated(
            scrollDirection: Axis.horizontal,
            itemCount: chords.length,
            separatorBuilder: (_, _) => const SizedBox(width: AppSpace.md),
            itemBuilder: (context, i) {
              final c = chords[i];
              final selected = interactive && model.previewChord == c;
              final diagram = isPiano
                  ? PianoChordDiagram(
                      key: ValueKey('diagram-$c'),
                      chord: c,
                      label: chordName(c, noteNames),
                      noteNames: noteNames,
                      width: pianoW,
                      highlight: selected,
                    )
                  : (isBass
                        ? BassChordDiagram(
                            key: ValueKey('diagram-$c'),
                            chord: c,
                            label: chordName(c, noteNames),
                            width: width,
                            leftHanded: leftHanded,
                            highlight: selected,
                          )
                        : ChordDiagram(
                            key: ValueKey('diagram-$c'),
                            chord: c,
                            label: chordName(c, noteNames),
                            width: width,
                            leftHanded: leftHanded,
                            highlight: selected,
                          ));
              if (!interactive) return diagram;
              return Material(
                color: selected ? scheme.primary.withValues(alpha: .12) : Colors.transparent,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(r),
                  side: BorderSide(color: selected ? scheme.primary : Colors.transparent, width: 1.5),
                ),
                clipBehavior: Clip.antiAlias,
                child: InkWell(
                  onTap: () => _togglePreview(c),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: AppSpace.xs, vertical: 4),
                    child: diagram,
                  ),
                ),
              );
            },
          ),
        );
      },
    );
  }

  Widget _sheetView(BuildContext context, Song played) {
    final distinct = played.distinctChords;
    return Listener(
      onPointerSignal: (event) {
        if (event is PointerScrollEvent && model.sheetAutoScrolling) {
          _stopAutoScroll();
        }
      },
      child: NotificationListener<UserScrollNotification>(
        onNotification: (n) {
          if (n.direction != ScrollDirection.idle && model.sheetAutoScrolling) {
            _stopAutoScroll();
          }
          return false;
        },
        child: ListView(
          key: const ValueKey('sheet-scroll'),
          controller: _sheetScroll,
          padding: const EdgeInsets.all(AppSpace.lg),
          children: [
        if (distinct.isNotEmpty)
          _SheetCard(
            key: const ValueKey('sheet-diagrams-card'),
            toggleKey: const ValueKey('toggle-sheet-diagrams'),
            icon: switch (model.chordDiagramMode) {
              'piano' => Icons.piano_outlined,
              'bass' => Icons.waves,
              _ => Icons.grid_on_outlined,
            },
            title: tr('Chord diagrams'),
            badge: '${distinct.length}',
            open: model.showSheetDiagrams,
            onToggle: () => model.toggleSheetSection('diagrams'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                SegmentedButton<String>(
                  key: const ValueKey('sheet-chord-mode'),
                  showSelectedIcon: false,
                  style: const ButtonStyle(visualDensity: VisualDensity.compact),
                  segments: [
                    ButtonSegment(value: 'guitar', icon: const Icon(Icons.grid_on_outlined, size: 15), label: Text(tr('Guitar'))),
                    ButtonSegment(value: 'piano', icon: const Icon(Icons.piano_outlined, size: 15), label: Text(tr('Piano'))),
                    ButtonSegment(value: 'bass', icon: const Icon(Icons.waves, size: 15), label: Text(tr('Bass'))),
                  ],
                  selected: {model.chordDiagramMode},
                  onSelectionChanged: (v) => model.setChordDiagramMode(v.first),
                ),
                const SizedBox(height: AppSpace.sm),
                _diagramRow(context, played, interactive: true),
              ],
            ),
          ),
        ..._aiCards(context),
        const SizedBox(height: AppSpace.md),
        _SheetCard(
          key: const ValueKey('sheet-chords-card'),
          toggleKey: const ValueKey('toggle-sheet-chords'),
          icon: Icons.music_note_outlined,
          title: tr('Chords'),
          badge: tr('Click a chord for fingering'),
          open: model.showSheetChords,
          onToggle: () => model.toggleSheetSection('chords'),
          child: SheetText(song: played, noteNames: noteNames, selected: model.previewChord, onSelectChord: _togglePreview, cardTitle: tr('Chords')),
        ),
        if (model.current != null &&
            ((model.current!.source.kind == SourceKind.ai && !model.current!.hasAudio) ||
                (model.suggestedVideosForId == model.currentId &&
                    (model.searchingVideos || model.suggestedVideos.isNotEmpty || model.videoSearchError != null)))) ...[
          const SizedBox(height: AppSpace.md),
          SuggestedVideosCard(
            model: model,
            queryFallback: [model.current!.title, model.current!.artist].where((s) => s.trim().isNotEmpty).join(' '),
            forSongId: model.currentId,
          ),
        ],
        SoloTabsView(model: model),
          ],
        ),
      ),
    );
  }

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
            decoration: InputDecoration(
              helperText: '${tr('ChordPro: {title: …}, [G]chords in the words, {start_of_chorus} … {end_of_chorus}')}\n${tr('Done or Esc saves and closes; Cancel drops the changes. Ctrl+Z undoes typing.')}',
              helperMaxLines: 3,
            ),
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
  const SheetText({super.key, required this.song, required this.noteNames, this.current, this.selected, this.onSelectChord, this.cardTitle});
  final Song song;
  final NoteNaming noteNames;

  /// The card's own heading: a section of the same name ({start_of_grid: Chords}) shows no
  /// second heading.
  final String? cardTitle;

  /// A chord to highlight (Practice).
  final Chord? current;

  /// A chord currently shown in the guitar handling preview.
  final Chord? selected;

  /// Called when the user clicks a chord to inspect its guitar fingering.
  final ValueChanged<Chord>? onSelectChord;

  Widget _chordPill(BuildContext context, Chord chord, TextStyle? style) {
    final label = chordName(chord, noteNames);
    if (onSelectChord == null) return Text(label, style: style);
    final scheme = Theme.of(context).colorScheme;
    final active = selected == chord;
    final r = cornerSizes(context).small;
    return Material(
      color: active ? scheme.primary.withValues(alpha: .18) : Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(r),
        side: BorderSide(color: active ? scheme.primary : Colors.transparent),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: () => onSelectChord!(chord),
        hoverColor: scheme.primary.withValues(alpha: .10),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
          child: Text(label, style: style),
        ),
      ),
    );
  }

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
          if (s.name.isNotEmpty && !_sameAsCard(s.name)) Padding(padding: const EdgeInsets.only(top: AppSpace.md, bottom: AppSpace.xs), child: Text(s.name, style: text.titleSmall?.copyWith(color: accentText(context)))),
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

  bool _sameAsCard(String name) {
    final t = cardTitle?.trim().toLowerCase();
    final n = name.trim().toLowerCase();
    return t != null && (n == t || n == 'chords');
  }

  /// Bars as a lead sheet: four to a row (two when narrow), bar lines between.
  Widget _bars(BuildContext context, List<List<Chord>> bars) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final chordStyle = text.titleMedium?.copyWith(color: accentText(context), fontWeight: FontWeight.w700);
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
                                    spacing: AppSpace.sm,
                                    runSpacing: 2,
                                    children: [for (final c in bars[i]) _chordPill(context, c, chordStyle)],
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
    final chordStyle = text.bodyMedium?.copyWith(color: accentText(context), fontWeight: FontWeight.w700);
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
              child: _chordPill(context, c.chord, chordStyle),
            ),
          Container(width: 2, height: 24, color: scheme.outlineVariant),
        ],
      );
    }
    // words with the chord that starts on them above
    final pieces = <(Chord?, String)>[];
    final chords = [...l.chords]..sort((a, b) => a.offset - b.offset);
    var at = 0;
    void words(String part, Chord? chord) {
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
      words(l.lyrics.substring(from, to), chords[i].chord);
    }
    if (at < l.lyrics.length && chords.isNotEmpty) words(l.lyrics.substring(at), null);
    return Wrap(
      children: [
        for (final (chord, word) in pieces)
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.only(right: AppSpace.xs),
                child: chord == null ? Text(' ', style: chordStyle) : _chordPill(context, chord, chordStyle),
              ),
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
    final raw = model.base?.tempo;
    final base = raw != null && raw.isFinite && raw > 0 ? raw : null;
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

/// Time signature choice (`4/4`, `3/4`, `5/4`, `6/8`, `7/8`, …) for the open song; kept per song.
class TimeSignatureChoice extends StatelessWidget {
  const TimeSignatureChoice({super.key, required this.model});
  final ChordsModel model;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final ts = model.effectiveTimeSignature;
    final det = model.detectedTimeSignature;
    final isOverride = model.practiceState.timeSignature != null;
    return Tooltip(
      message: tr('Time signature'),
      child: PopupMenuButton<String>(
        key: const ValueKey('time-signature-choice'),
        tooltip: '',
        onSelected: (v) {
          if (v == 'auto') {
            model.setTimeSignature(null);
          } else {
            final parsed = TimeSignature.tryParse(v);
            if (parsed != null) model.setTimeSignature(parsed);
          }
        },
        itemBuilder: (context) => [
          PopupMenuItem<String>(
            value: 'auto',
            child: Row(
              children: [
                Icon(
                  !isOverride ? Icons.check : Icons.auto_awesome,
                  size: 16,
                  color: !isOverride ? scheme.primary : scheme.onSurfaceVariant,
                ),
                const SizedBox(width: AppSpace.sm),
                Text(trf('Auto ({0})', [det.label])),
              ],
            ),
          ),
          const PopupMenuDivider(),
          for (final preset in TimeSignature.presets)
            PopupMenuItem<String>(
              value: preset.label,
              child: Row(
                children: [
                  Icon(
                    isOverride && ts == preset ? Icons.check : Icons.music_note_outlined,
                    size: 16,
                    color: isOverride && ts == preset ? scheme.primary : scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: AppSpace.sm),
                  Text(preset.label),
                ],
              ),
            ),
        ],
        child: Chip(
          avatar: Icon(
            Icons.av_timer_rounded,
            size: 16,
            color: isOverride ? scheme.primary : scheme.onSurfaceVariant,
          ),
          label: Text(ts.label),
          visualDensity: VisualDensity.compact,
          side: isOverride ? BorderSide(color: scheme.primary.withValues(alpha: .65)) : null,
        ),
      ),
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
        return Padding(
          padding: const EdgeInsets.only(top: AppSpace.md),
          child: _SheetCard(
            key: const ValueKey('sheet-solo-card'),
            toggleKey: const ValueKey('toggle-sheet-solo'),
            icon: Icons.graphic_eq,
            title: tr('Solo'),
            badge: '${tabs.length}',
            open: model.showSheetSolo,
            onToggle: () => model.toggleSheetSection('solo'),
            child: Column(
              key: const ValueKey('solo-tabs'),
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < tabs.length; i++) ...[
                  Padding(
                    padding: EdgeInsets.only(top: i == 0 ? 0 : AppSpace.md, bottom: AppSpace.xs),
                    child: Text(
                      '${tabs.length == 1 ? tr('Solo') : trf('Solo {0}', [i + 1])} · ${durationLabel(tabs[i].start)}–${durationLabel(tabs[i].end)}',
                      style: text.titleSmall?.copyWith(color: accentText(context)),
                    ),
                  ),
                  SingleChildScrollView(
                    scrollDirection: Axis.horizontal,
                    child: SelectableText(tabs[i].lines.join('\n'), key: ValueKey('solo-tab-$i'), style: style),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }
}

/// Collapsible card used on the Sheet page (matching the collapsible Timeline cards).
class _SheetCard extends StatelessWidget {
  const _SheetCard({
    super.key,
    required this.toggleKey,
    required this.icon,
    required this.title,
    required this.open,
    required this.onToggle,
    required this.child,
    this.badge,
  });

  final Key toggleKey;
  final IconData icon;
  final String title;
  final String? badge;
  final bool open;
  final VoidCallback onToggle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final r = cornerSizes(context).control;
    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(r),
        side: BorderSide(color: scheme.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: true,
            expanded: open,
            label: title,
            child: InkWell(
              key: toggleKey,
              onTap: onToggle,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpace.md, vertical: AppSpace.sm),
                child: LayoutBuilder(
                  builder: (context, box) => Row(
                    children: [
                      Icon(open ? Icons.expand_more : Icons.chevron_right, size: 18, color: scheme.onSurfaceVariant),
                      const SizedBox(width: AppSpace.xs),
                      Icon(icon, size: 16, color: open ? scheme.primary : scheme.onSurfaceVariant),
                      const SizedBox(width: AppSpace.xs),
                      Expanded(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: text.titleSmall?.copyWith(color: open ? scheme.onSurface : scheme.onSurfaceVariant, fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (badge != null && badge!.isNotEmpty) ...[
                        const SizedBox(width: AppSpace.sm),
                        ConstrainedBox(
                          constraints: BoxConstraints(maxWidth: box.maxWidth * 0.55),
                          child: Text(
                            badge!,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (open) ...[
            Divider(height: 1, color: scheme.outlineVariant),
            Padding(padding: const EdgeInsets.all(AppSpace.md), child: child),
          ],
        ],
      ),
    );
  }
}

/// Computes sounding frequencies (Hz) for auditioning [chord] in [mode] (`'guitar'`, `'piano'`,
/// or `'bass'`), respecting [capo], [preferOpen] voicing, and concert pitch [a4Hz].
///
/// Since [chord] on the Sheet is the *played* chord shape (already transposed by the sheet's
/// transpose setting and shifted down by [capo]), adding [capo] semitones produces the exact
/// sounding pitch.
List<double> chordPreviewFrequencies(
  Chord chord, {
  required String mode,
  int capo = 0,
  bool preferOpen = true,
  double a4Hz = defaultTunerA4Hz,
}) {
  const guitarOpenMidi = [40, 45, 50, 55, 59, 64]; // E2 A2 D3 G3 B3 E4
  const bassOpenMidi = [28, 33, 38, 43]; // E1 A1 D2 G2
  final freqs = <double>[];
  if (mode == 'piano') {
    for (final k in pianoKeysForChord(chord)) {
      final hz = midiToHz(48 + k + capo, a4Hz: a4Hz);
      if (hz >= 25.0 && hz <= 2000.0) freqs.add(hz);
    }
  } else if (mode == 'bass') {
    final bass = bassShapeForChord(chord);
    for (var s = 0; s < bassOpenMidi.length && s < bass.frets.length; s++) {
      final f = bass.frets[s];
      if (f < 0) continue;
      final hz = midiToHz(bassOpenMidi[s] + f + capo, a4Hz: a4Hz);
      if (hz >= 25.0 && hz <= 2000.0) freqs.add(hz);
    }
  } else {
    final shape = GuitarShapes.shapeFor(chord, preferOpen: preferOpen) ??
        GuitarShapes.shapeFor(chord, preferOpen: !preferOpen);
    if (shape != null) {
      for (var s = 0; s < guitarOpenMidi.length && s < shape.frets.length; s++) {
        final f = shape.frets[s];
        if (f < 0) continue;
        final hz = midiToHz(guitarOpenMidi[s] + f + capo, a4Hz: a4Hz);
        if (hz >= 25.0 && hz <= 2000.0) freqs.add(hz);
      }
    }
    if (freqs.isEmpty) {
      for (final k in pianoKeysForChord(chord)) {
        final hz = midiToHz(48 + k + capo, a4Hz: a4Hz);
        if (hz >= 25.0 && hz <= 2000.0) freqs.add(hz);
      }
    }
  }
  return freqs.take(6).toList();
}

/// Pinned chord voicing / fingering preview (Guitar fretboard or Piano keys) shown when clicking
/// any chord on the Sheet page.
class _GuitarHandlingPreview extends StatefulWidget {
  const _GuitarHandlingPreview({
    super.key,
    required this.chord,
    required this.noteNames,
    required this.leftHanded,
    required this.capo,
    required this.a4Hz,
    required this.chordMode,
    required this.onChordMode,
    required this.onClose,
    this.onHearChord,
    this.onAskAi,
  });

  final Chord chord;
  final NoteNaming noteNames;
  final bool leftHanded;
  final int capo;
  final double a4Hz;
  final String chordMode;
  final ValueChanged<String> onChordMode;
  final VoidCallback onClose;
  final ValueChanged<List<double>>? onHearChord;
  final ValueChanged<String>? onAskAi;

  @override
  State<_GuitarHandlingPreview> createState() => _GuitarHandlingPreviewState();
}

class _GuitarHandlingPreviewState extends State<_GuitarHandlingPreview> {
  bool _preferOpen = true;

  @override
  void didUpdateWidget(_GuitarHandlingPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.chord != widget.chord) _preferOpen = true;
  }

  static const _stringNames = ['E', 'A', 'D', 'G', 'B', 'e'];

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final r = cornerSizes(context).control;
    final openShape = GuitarShapes.shapeFor(widget.chord, preferOpen: true);
    final barreShape = GuitarShapes.shapeFor(widget.chord, preferOpen: false);
    final hasAlt = openShape != null && barreShape != null && openShape != barreShape;
    final shape = _preferOpen ? openShape : (barreShape ?? openShape);
    final name = chordName(widget.chord, widget.noteNames);
    final order = widget.leftHanded ? const [5, 4, 3, 2, 1, 0] : const [0, 1, 2, 3, 4, 5];

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: (MediaQuery.sizeOf(context).height * .36).clamp(160.0, 260.0)),
      child: Material(
        color: scheme.surfaceContainer,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Divider(height: 1, color: scheme.primary.withValues(alpha: .45)),
            Flexible(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: AppSpace.lg, vertical: AppSpace.md),
                child: LayoutBuilder(
                  builder: (context, box) {
                    final narrow = box.maxWidth < 520;
                    final isPiano = widget.chordMode == 'piano';
                    final isBass = widget.chordMode == 'bass';
                    final bassShape = isBass ? bassShapeForChord(widget.chord) : null;
                    final bassOrder = widget.leftHanded ? const [3, 2, 1, 0] : const [0, 1, 2, 3];
                    final diagram = isPiano
                        ? PianoChordDiagram(
                            key: const ValueKey('chord-preview-diagram'),
                            chord: widget.chord,
                            label: name,
                            noteNames: widget.noteNames,
                            width: narrow ? 148 : 196,
                            highlight: true,
                          )
                        : (isBass
                              ? BassChordDiagram(
                                  key: const ValueKey('chord-preview-diagram'),
                                  chord: widget.chord,
                                  label: name,
                                  width: narrow ? 88 : 108,
                                  leftHanded: widget.leftHanded,
                                  highlight: true,
                                )
                              : ChordDiagram(
                                  key: const ValueKey('chord-preview-diagram'),
                                  chord: widget.chord,
                                  label: name,
                                  width: narrow ? 88 : 108,
                                  leftHanded: widget.leftHanded,
                                  highlight: true,
                                  shapeOf: (_) => shape,
                                ));
                    final details = Column(
                      key: const ValueKey('chord-preview-guide'),
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Row(
                          children: [
                            Expanded(
                              child: Wrap(
                                spacing: AppSpace.sm,
                                runSpacing: AppSpace.xs,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  Text(name, style: text.titleLarge?.copyWith(color: accentText(context), fontWeight: FontWeight.w700)),
                                  if (widget.onHearChord != null)
                                    IconButton.filledTonal(
                                      key: const ValueKey('chord-preview-play'),
                                      tooltip: tr('Hear this chord'),
                                      visualDensity: VisualDensity.compact,
                                      onPressed: () {
                                        final freqs = chordPreviewFrequencies(
                                          widget.chord,
                                          mode: widget.chordMode,
                                          capo: widget.capo,
                                          preferOpen: _preferOpen,
                                          a4Hz: widget.a4Hz,
                                        );
                                        if (freqs.isNotEmpty) widget.onHearChord!(freqs);
                                      },
                                      icon: const Icon(Icons.volume_up_rounded, size: 18),
                                    ),
                                  SegmentedButton<String>(
                                    key: const ValueKey('preview-mode-toggle'),
                                    showSelectedIcon: false,
                                    style: const ButtonStyle(visualDensity: VisualDensity.compact),
                                    segments: [
                                      ButtonSegment(value: 'guitar', label: Text(tr('Guitar'))),
                                      ButtonSegment(value: 'piano', label: Text(tr('Piano'))),
                                      ButtonSegment(value: 'bass', label: Text(tr('Bass'))),
                                    ],
                                    selected: {widget.chordMode},
                                    onSelectionChanged: (v) => widget.onChordMode(v.first),
                                  ),
                                  if (!isPiano && !isBass && shape != null)
                                    _badge(
                                      context,
                                      shape.barre != null ? tr('Barre chord') : tr('Open chord'),
                                      accent: shape.barre == null,
                                    ),
                                  if (!isPiano && !isBass && shape != null && shape.baseFret > 1) _badge(context, trf('fret {0}', [shape.baseFret])),
                                  if (isBass && bassShape != null && bassShape.baseFret > 1) _badge(context, trf('fret {0}', [bassShape.baseFret])),
                                  if (!isPiano && !isBass && widget.capo > 0) _badge(context, trf('Capo {0}', [widget.capo])),
                                  if (!isPiano && !isBass && hasAlt)
                                    SegmentedButton<bool>(
                                      key: const ValueKey('preview-voicing-toggle'),
                                      showSelectedIcon: false,
                                      style: const ButtonStyle(visualDensity: VisualDensity.compact),
                                      segments: [
                                        ButtonSegment(value: true, label: Text(tr('Open'))),
                                        ButtonSegment(value: false, label: Text(tr('Barre'))),
                                      ],
                                      selected: {_preferOpen},
                                      onSelectionChanged: (v) => setState(() => _preferOpen = v.first),
                                    ),
                                ],
                              ),
                            ),
                            if (widget.onAskAi != null)
                              TextButton.icon(
                                key: const ValueKey('chord-preview-ask'),
                                style: const ButtonStyle(visualDensity: VisualDensity.compact),
                                onPressed: () => widget.onAskAi!(name),
                                icon: const Icon(Icons.auto_awesome_outlined, size: 16),
                                label: Text(tr('Ask AI')),
                              ),
                            IconButton(
                              key: const ValueKey('chord-preview-close'),
                              tooltip: tr('Dismiss'),
                              visualDensity: VisualDensity.compact,
                              onPressed: widget.onClose,
                              icon: const Icon(Icons.close, size: 18),
                            ),
                          ],
                        ),
                        const SizedBox(height: AppSpace.sm),
                        if (isPiano) ...[
                          Text(
                            trf('Notes: {0}', [pianoNotesReadout(widget.chord, widget.noteNames)]),
                            style: text.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            tr('Root key is marked with a solid dot; play the chord tones together or arpeggiate.'),
                            style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ] else if (isBass && bassShape != null) ...[
                          Wrap(
                            spacing: AppSpace.sm,
                            runSpacing: AppSpace.xs,
                            children: [
                              for (final s in bassOrder) _stringCell(context, bassStringNames[s], bassShape.frets[s], bassShape.fingers[s], r),
                            ],
                          ),
                          const SizedBox(height: AppSpace.sm),
                          Text(
                            '${trf('Notes: {0}', [pianoNotesReadout(widget.chord, widget.noteNames)])} · ${tr('1 Index · 2 Middle · 3 Ring · 4 Pinky')}',
                            style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ] else if (shape == null)
                          Text(tr('No diagram for this chord'), style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant))
                        else ...[
                          Wrap(
                            spacing: AppSpace.sm,
                            runSpacing: AppSpace.xs,
                            children: [
                              for (final s in order) _stringCell(context, _stringNames[s], shape.frets[s], shape.fingers[s], r),
                            ],
                          ),
                          const SizedBox(height: AppSpace.sm),
                          Text(
                            [
                              if (shape.barre != null) trf('Barre fret {0} (finger {1})', [shape.barre!.fret, shape.barre!.finger]),
                              tr('1 Index · 2 Middle · 3 Ring · 4 Pinky'),
                            ].join(' · '),
                            style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                          ),
                        ],
                      ],
                    );
                    if (narrow) {
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          details,
                          const SizedBox(height: AppSpace.sm),
                          Center(child: diagram),
                        ],
                      );
                    }
                    return Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        diagram,
                        const SizedBox(width: AppSpace.xl),
                        Expanded(child: details),
                      ],
                    );
                  },
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _badge(BuildContext context, String label, {bool accent = false}) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: accent ? scheme.primary.withValues(alpha: .14) : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: accent ? scheme.primary.withValues(alpha: .45) : scheme.outlineVariant),
      ),
      child: Text(label, style: text.labelSmall?.copyWith(color: accent ? accentText(context) : scheme.onSurfaceVariant, fontWeight: FontWeight.w600)),
    );
  }

  Widget _stringCell(BuildContext context, String stringName, int fret, int finger, double r) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final muted = fret < 0;
    final open = fret == 0;
    return Container(
      constraints: const BoxConstraints(minWidth: 52),
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
      decoration: BoxDecoration(
        color: muted ? scheme.surfaceContainerLow : scheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(r),
        border: Border.all(color: fret > 0 ? scheme.primary.withValues(alpha: .45) : scheme.outlineVariant),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(stringName, style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontWeight: FontWeight.w700)),
          const SizedBox(height: 2),
          Text(
            muted ? '×' : (open ? 'O' : '$fret'),
            style: text.titleSmall?.copyWith(
              color: muted ? scheme.onSurfaceVariant : (open ? scheme.onSurface : scheme.primary),
              fontWeight: FontWeight.w700,
              fontFeatures: const [FontFeature.tabularFigures()],
            ),
          ),
          if (finger > 0) ...[
            const SizedBox(height: 2),
            Container(
              width: 18,
              height: 18,
              alignment: Alignment.center,
              decoration: BoxDecoration(color: scheme.primary, shape: BoxShape.circle),
              child: Text(
                '$finger',
                style: text.labelSmall?.copyWith(color: scheme.onPrimary, fontWeight: FontWeight.w700, height: 1),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
