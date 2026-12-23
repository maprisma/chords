import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:maprisma_ui/update.dart';
import 'package:maprisma_ui/voice.dart';

import 'app_look.dart';
import 'core_bridge.dart';
import 'home.dart' show Section, askText;
import 'labels.dart';
import 'library_groups.dart';
import 'model.dart';
import 'notes_export.dart';
import 'pdf_export.dart';
import 'rhythm_page.dart' show showWebRhythmPacksDialog;
import 'rhythm_painter.dart' show RhythmMiniStripPainter;
import 'theme.dart';

/// The start page: one calm, unified quick-add bar (YouTube link, Ask AI, audio file drop,
/// Listen, or pasted chord sheet) followed immediately by the user's song library with search,
/// sort, filters and one-click Practice.
class LibraryPage extends StatefulWidget {
  const LibraryPage({
    super.key,
    required this.model,
    required this.settings,
    required this.askField,
    required this.onOpen,
    required this.onPaste,
    required this.onTakeText,
    required this.onSetting,
    required this.onHelp,
    this.onOpenFile,
    this.onOpenRhythm,
    this.onAskAiRhythm,
    this.updater,
    this.onOpenSettings,
  });
  final ChordsModel model;
  final void Function(String key, Object? value) onSetting;
  final Map<String, dynamic> settings;
  final TextEditingController askField;
  final Future<void> Function(String id, Section page) onOpen;
  final Future<void> Function() onPaste;
  final Future<void> Function(String text) onTakeText;
  final VoidCallback onHelp;

  /// "Open audio file…" (Ctrl+O): the desktop's file chooser.
  final Future<void> Function()? onOpenFile;
  final VoidCallback? onOpenRhythm;
  final VoidCallback? onAskAiRhythm;
  final Updater? updater;
  final VoidCallback? onOpenSettings;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  late final search = TextEditingController(text: widget.model.query);
  final askFocus = FocusNode(debugLabel: 'ask-field');
  String _libraryTab = 'songs'; // 'songs' | 'rhythms'
  RhythmSource? _rhythmSourceFilter;
  bool _rhythmFavOnly = false;
  ChordsModel get model => widget.model;

  @override
  void initState() {
    super.initState();
    widget.askField.addListener(_onAskFieldChanged);
  }

  @override
  void didUpdateWidget(covariant LibraryPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.askField != widget.askField) {
      oldWidget.askField.removeListener(_onAskFieldChanged);
      widget.askField.addListener(_onAskFieldChanged);
    }
  }

  void _onAskFieldChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.askField.removeListener(_onAskFieldChanged);
    search.dispose();
    askFocus.dispose();
    super.dispose();
  }

  bool get _hasYouTubeInput => findYouTubeUrl(widget.askField.text) != null;

  static bool _isLink(String words) => findYouTubeUrl(words) != null || isYouTubeHostUrl(words) || RegExp(r'^https?://', caseSensitive: false).hasMatch(words);

  /// Smart input: YouTube links (and other URLs) go through takeText so valid YouTube links
  /// import immediately and invalid URLs explain why.
  void _importLink(String words) {
    final yt = findYouTubeUrl(words);
    if (yt != null) {
      widget.askField.clear();
      unawaited(widget.onTakeText(yt));
      return;
    }
    unawaited(widget.onTakeText(words));
  }

  /// Enter in the quick-add field: a link imports; plain words only search the library. Asking
  /// the AI (which may cost tokens) needs the button: Enter here never sends anything to an AI.
  void _enter() {
    final words = widget.askField.text.trim();
    if (words.isEmpty || model.busy) return;
    if (_isLink(words)) {
      _importLink(words);
      return;
    }
    search.text = words;
    model.setQuery(words);
    // no "Ask AI" action in the notice (1.7.9): a send only from the button, under which the
    // destination and the forwarding warning are shown
    if (model.aiPossible) model.notice(tr('Enter searches your library. To look the song up, press Ask AI.'));
  }

  /// The button: Import for a link, else Ask AI (an explicit click), bound to the helper the
  /// hint under the field named in the frame the click landed on ([shown], taken in [_quickAddCard]).
  void _go(ShownHelper shown) {
    final words = widget.askField.text.trim();
    if (words.isEmpty || model.busy) return;
    if (_isLink(words)) {
      _importLink(words);
      return;
    }
    if (!model.aiPossible) {
      model.notice(tr('Ask AI is off. Turn it on in Settings › AI.'));
      return;
    }
    unawaited(model.askAiForSong(words, shown: shown));
  }

  Future<void> _showPasteMenu(BuildContext context, Offset globalPosition) async {
    final overlay = Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final pos = RelativeRect.fromRect(Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 0, 0), Offset.zero & overlay.size);
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final choice = await showMenu<String>(
      context: context,
      position: pos,
      constraints: const BoxConstraints(minWidth: 260, maxWidth: 360),
      items: [
        PopupMenuItem<String>(
          key: const ValueKey('context-paste'),
          value: 'paste',
          enabled: !model.busy,
          child: Tooltip(
            message: tr('Paste a YouTube link, audio file path or chord sheet (Ctrl+V)'),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.content_paste, size: 18, color: model.busy ? scheme.outline : scheme.primary),
                const SizedBox(width: 10),
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(tr('Paste'), style: text.bodyMedium?.copyWith(fontWeight: FontWeight.w600)),
                      Text(
                        tr('YouTube link, file path or chord sheet (Ctrl+V)'),
                        style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
    if (choice == 'paste' && mounted) await widget.onPaste();
  }

  Future<void> _pasteChords() async {
    final text = await showDialog<String>(context: context, builder: (_) => const PasteChordsDialog());
    if (text != null && text.trim().isNotEmpty) await model.importText(text);
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final count = model.entries.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(AppSpace.lg, AppSpace.md, AppSpace.lg, AppSpace.md),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(tr('Library'), style: text.titleLarge),
                    const SizedBox(height: 2),
                    Text(
                      tr('Every song you import is kept here, ready to practise again.'),
                      style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              if (widget.updater case final updater?)
                UpdateHeaderButton(
                  updater: updater,
                  onOpenSettings: widget.onOpenSettings,
                  language: currentLanguage,
                ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          // slivers: the song rows (flat, or the group cards) are built only as they scroll in,
          // so a library of thousands of songs stays fast
          child: CustomScrollView(
            key: const ValueKey('library-list'),
            slivers: [
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(AppSpace.lg, AppSpace.lg, AppSpace.lg, 0),
                sliver: SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _quickAddCard(context),
                      const SizedBox(height: AppSpace.lg),
                      _songsHeader(context),
                    ],
                  ),
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(AppSpace.lg, 0, AppSpace.lg, AppSpace.lg),
                sliver: _libraryTab == 'rhythms' ? _rhythms(context) : _songs(context),
              ),
            ],
          ),
        ),
        WindowFooter(
          leading: Text(
            key: const ValueKey('disk-usage'),
            count == 1 ? trf('1 song · {0} on disk', [sizeLabel(model.diskUsage)]) : trf('{0} songs · {1} on disk', [count, sizeLabel(model.diskUsage)]),
            style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()]),
          ),
          children: const [],
        ),
      ],
    );
  }

  /// Unified, calm Quick-Add surface (also acts as the drop zone and live import/Listen panel).
  Widget _quickAddCard(BuildContext context) {
    // the helper the hint under the quick-add field names in this frame (none while it names
    // none): Ask AI is bound to it at the click (1.7.10)
    final shown = _aiShown();
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final job = model.job;
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onSecondaryTapUp: (d) => unawaited(_showPasteMenu(context, d.globalPosition)),
      child: Container(
        key: const ValueKey('drop-zone'),
        decoration: BoxDecoration(
          color: scheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(corners(context)),
          border: Border.all(color: job != null ? scheme.primary.withValues(alpha: .55) : scheme.outlineVariant, width: 1.5),
        ),
        padding: const EdgeInsets.all(AppSpace.lg),
        child: job != null
            ? (job.listening ? _recording(context, job) : _progress(context, job))
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: .14),
                          borderRadius: BorderRadius.circular(cornerSizes(context).control),
                        ),
                        child: Icon(Icons.queue_music, size: 20, color: scheme.primary),
                      ),
                      const SizedBox(width: AppSpace.md),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(tr('Drop an audio file or paste a YouTube link'), style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700)),
                            Text(
                              tr('Drop an audio file or YouTube link anywhere, right-click to paste, listen to desktop sound, or ask AI.'),
                              style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: AppSpace.md),
                  LayoutBuilder(
                    builder: (context, box) {
                      final ai = model.aiPossible;
                      final link = _hasYouTubeInput || !ai;
                      final field = TextField(
                        key: const ValueKey('ask-field'),
                        controller: widget.askField,
                        focusNode: askFocus,
                        enabled: !model.busy,
                        onSubmitted: (_) => _enter(),
                        decoration: InputDecoration(
                          hintText: ai ? tr('Paste a YouTube link, or type title and artist for Ask AI…') : tr('Paste a YouTube link…'),
                          prefixIcon: Icon(link ? Icons.ondemand_video_outlined : Icons.auto_awesome_outlined, size: 18),
                          suffixIcon: MicButton(appId: 'com.maprisma.Chords', tr: tr, controller: widget.askField, focusNode: askFocus, enabled: !model.busy),
                        ),
                      );
                      final go = FilledButton.icon(
                        key: const ValueKey('ask-go'),
                        onPressed: model.busy ? null : () => _go(shown),
                        icon: Icon(link ? Icons.download : Icons.auto_awesome_outlined, size: 18),
                        label: Text(link ? tr('Import') : tr('Ask AI')),
                      );
                      if (box.maxWidth < 300 * MediaQuery.textScalerOf(context).scale(1)) {
                        return Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            field,
                            const SizedBox(height: AppSpace.sm),
                            Align(alignment: Alignment.centerRight, child: go),
                          ],
                        );
                      }
                      return Row(
                        children: [
                          Expanded(child: field),
                          const SizedBox(width: AppSpace.sm),
                          go,
                        ],
                      );
                    },
                  ),
                  // what pressing Ask AI costs, right where it is pressed (the Ask AI page has the long hint)
                  if (_aiHint() case final hint?)
                    Padding(
                      padding: const EdgeInsets.only(top: AppSpace.xs, left: AppSpace.xs),
                      child: Text(hint, key: const ValueKey('ask-field-hint'), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                    ),
                  if (_aiWarning() case final warning?)
                    Padding(
                      padding: const EdgeInsets.only(left: AppSpace.xs),
                      child: Text(warning, key: const ValueKey('ask-field-warning'), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                    ),
                  const SizedBox(height: AppSpace.md),
                  Wrap(
                    spacing: AppSpace.sm,
                    runSpacing: AppSpace.sm,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (widget.onOpenFile != null)
                        Tooltip(
                          message: tr('Choose an audio file or chord sheet to import (Ctrl+O)'),
                          child: FilledButton.tonalIcon(
                            key: const ValueKey('open-file'),
                            onPressed: () => unawaited(widget.onOpenFile!()),
                            icon: const Icon(Icons.folder_open_outlined, size: 18),
                            label: Text(tr('Open audio file…')),
                          ),
                        ),
                      Tooltip(
                        message: tr('Paste a YouTube link, audio file path or chord sheet (Ctrl+V)'),
                        child: FilledButton.tonalIcon(
                          key: const ValueKey('paste-link'),
                          onPressed: widget.onPaste,
                          icon: const Icon(Icons.content_paste, size: 18),
                          label: Text(tr('Paste')),
                        ),
                      ),
                      Tooltip(
                        message: tr('Records what your desktop plays: start the song anywhere, e.g. in your browser.'),
                        child: OutlinedButton.icon(
                          key: const ValueKey('listen'),
                          onPressed: () => model.startListening(),
                          icon: const Icon(Icons.hearing, size: 18),
                          label: Text(tr('Listen')),
                        ),
                      ),
                      OutlinedButton.icon(
                        key: const ValueKey('paste-chords'),
                        onPressed: _pasteChords,
                        icon: const Icon(Icons.edit_note, size: 18),
                        label: Text(tr('Paste chords…')),
                      ),
                    ],
                  ),
                  // "Keep a copy of dropped audio" is one setting: Settings › Practice and export
                ],
              ),
      ),
    );
  }

  /// Under the quick-add field while its button says Ask AI: where the title goes (the helper,
  /// a model server with its address) and what it costs; null when the button imports. The
  /// forwarding warning follows below it ([_aiWarning]).
  String? _aiHint() {
    final words = widget.askField.text.trim();
    if (words.isEmpty || !model.aiEnabled || _isLink(words)) return null;
    // the chosen helper is down: Ask AI stops (it never sends the title to another helper)
    final missing = model.aiHelperUnavailable;
    if (missing != null) return trf('{0} is not available. Start it or choose another helper in Settings › AI.', [missing]);
    final helper = model.aiHelperInUse;
    if (helper == null) return null;
    final to = ChordsModel.helperDestination(helper);
    if (modelServerAddress(helper['id'] as String) != null) {
      return trf('Ask AI sends the title to {0}. Enter only searches your library.', [to]);
    }
    return trf('Ask AI sends the title to {0} and uses its tokens. Enter only searches your library.', [to]);
  }

  /// The helper [_aiHint] and [_aiWarning] name (none while they name none or the button imports).
  ShownHelper _aiShown() {
    final words = widget.askField.text.trim();
    if (words.isEmpty || !model.aiEnabled || _isLink(words) || model.aiHelperUnavailable != null) return ChordsModel.noHelperShown;
    return model.aiHelperShown;
  }

  /// The forwarding warning under [_aiHint], whenever the button sends the title to a helper.
  String? _aiWarning() {
    final words = widget.askField.text.trim();
    if (words.isEmpty || !model.aiEnabled || _isLink(words) || model.aiHelperUnavailable != null) return null;
    return model.aiForwardingWarning;
  }

  /// Listen: a live level meter, the time, Stop and Cancel.
  Widget _recording(BuildContext context, ImportJob job) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final level = job.silent ? 0.0 : (job.level <= 0 ? 0.0 : (1 + log(job.level) / log(1000)).clamp(0.0, 1.0));
    final tabular = const [FontFeature.tabularFigures()];
    return Column(
      key: const ValueKey('recording'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.fiber_manual_record, color: scheme.error, size: 18),
            const SizedBox(width: AppSpace.sm),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(tr('Listening to the desktop’s sound'), style: text.titleSmall),
                  Text(tr('Start the song in your browser now.'), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                ],
              ),
            ),
            Text(
              key: const ValueKey('recording-time'),
              '${durationLabel(job.seconds)} / ${durationLabel(model.maxImportSeconds.toDouble())}',
              style: text.titleMedium?.copyWith(fontFeatures: tabular),
            ),
          ],
        ),
        const SizedBox(height: AppSpace.md),
        Row(
          children: [
            Icon(job.silent ? Icons.volume_off_outlined : Icons.volume_up_outlined, size: 18, color: scheme.onSurfaceVariant),
            const SizedBox(width: AppSpace.sm),
            Expanded(
              child: ClipRRect(
                borderRadius: BorderRadius.circular(cornerSizes(context).small),
                child: TweenAnimationBuilder<double>(
                  tween: Tween(end: level),
                  duration: const Duration(milliseconds: 180),
                  builder: (context, v, _) => LinearProgressIndicator(
                    key: const ValueKey('recording-level'),
                    value: v,
                    minHeight: 10,
                    color: v > .92 ? scheme.error : scheme.primary,
                    backgroundColor: scheme.surfaceContainerHighest,
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: AppSpace.xs),
        Text(
          job.silent ? tr('Silence: nothing is playing yet.') : tr('Recording stops by itself when the song is over.'),
          style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
        const SizedBox(height: AppSpace.md),
        Wrap(
          alignment: WrapAlignment.end,
          spacing: AppSpace.sm,
          children: [
            OutlinedButton(key: const ValueKey('recording-cancel'), onPressed: model.cancelImport, child: Text(tr('Cancel'))),
            FilledButton.icon(key: const ValueKey('recording-stop'), onPressed: job.started ? model.stopListening : null, icon: const Icon(Icons.stop), label: Text(tr('Stop and find the chords'))),
          ],
        ),
      ],
    );
  }

  Widget _progress(BuildContext context, ImportJob job) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    return Column(
      key: const ValueKey('import-progress'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            const SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2)),
            const SizedBox(width: AppSpace.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(stageLabel(job.stage), style: text.titleSmall),
                  Text(job.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
                ],
              ),
            ),
            const SizedBox(width: AppSpace.md),
            OutlinedButton(key: const ValueKey('import-cancel'), onPressed: model.cancelImport, child: Text(tr('Cancel'))),
          ],
        ),
        const SizedBox(height: AppSpace.md),
        LinearProgressIndicator(value: job.fraction),
      ],
    );
  }

  bool get _filtering =>
      model.query.isNotEmpty || model.tag != null || model.source != null || model.favourites || model.filterArtist != null || model.filterStyle != null || model.filterCategory != null;

  Future<void> _manageCategories() => showDialog<void>(context: context, builder: (_) => ManageCategoriesDialog(model: model));

  /// "Your songs", search, sort, the drop-downs and the filter chips.
  Widget _songsHeader(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final entries = model.entries;
    final rhythmsCount = model.allRhythmPresets.length;
    final hasSongs = model.allKinds.isNotEmpty;
    final tabSwitch = SegmentedButton<String>(
      key: const ValueKey('library-section-tab'),
      showSelectedIcon: false,
      style: const ButtonStyle(visualDensity: VisualDensity.compact),
      segments: [
        ButtonSegment(
          value: 'songs',
          icon: const Icon(Icons.library_music_outlined, size: 15),
          label: Text(entries.isEmpty ? tr('Songs') : '${tr('Songs')} (${entries.length})'),
        ),
        ButtonSegment(
          value: 'rhythms',
          icon: const Icon(Icons.graphic_eq_outlined, size: 15),
          label: Text('${tr('Rhythms')} ($rhythmsCount)'),
        ),
      ],
      selected: {_libraryTab},
      onSelectionChanged: (s) => setState(() => _libraryTab = s.first),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LayoutBuilder(
          builder: (context, box) {
            final narrow = box.maxWidth < 680 * MediaQuery.textScalerOf(context).scale(1);
            final titleRow = Wrap(
              spacing: AppSpace.sm,
              runSpacing: AppSpace.xs,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  _libraryTab == 'rhythms' ? tr('Rhythm presets') : tr('Your songs'),
                  style: text.titleMedium?.copyWith(fontWeight: FontWeight.w700),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
                tabSwitch,
              ],
            );
            final searchField = TextField(
              key: const ValueKey('library-search'),
              controller: search,
              onChanged: (v) {
                model.setQuery(v);
                if (_libraryTab == 'rhythms') setState(() {});
              },
              decoration: InputDecoration(
                hintText: _libraryTab == 'rhythms'
                    ? tr('Search rhythm, meter, style')
                    : tr('Search title, artist, tags'),
                prefixIcon: const Icon(Icons.search, size: 18),
                suffixIcon: search.text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: tr('Clear'),
                        icon: const Icon(Icons.close, size: 16),
                        onPressed: () {
                          search.clear();
                          model.setQuery('');
                          if (_libraryTab == 'rhythms') setState(() {});
                        },
                      ),
              ),
            );
            final sortBtn = PopupMenuButton<LibrarySort>(
              key: const ValueKey('library-sort'),
              tooltip: tr('Sort'),
              initialValue: model.sort,
              onSelected: model.setSort,
              itemBuilder: (_) => [
                PopupMenuItem(value: LibrarySort.addedDesc, child: Text(tr('Newest first'))),
                PopupMenuItem(value: LibrarySort.titleAsc, child: Text(tr('By title'))),
                PopupMenuItem(value: LibrarySort.lastPlayedDesc, child: Text(tr('Last practised'))),
              ],
              icon: const Icon(Icons.sort),
            );
            if (narrow) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  titleRow,
                  const SizedBox(height: AppSpace.sm),
                  Row(
                    children: [
                      Expanded(child: searchField),
                      if (_libraryTab == 'songs') ...[const SizedBox(width: AppSpace.xs), sortBtn],
                    ],
                  ),
                ],
              );
            }
            return Row(
              children: [
                Expanded(child: titleRow),
                const SizedBox(width: AppSpace.sm),
                SizedBox(width: min(240.0, box.maxWidth * .42), child: searchField),
                if (_libraryTab == 'songs') ...[
                  const SizedBox(width: AppSpace.xs),
                  sortBtn,
                ],
              ],
            );
          },
        ),
        const SizedBox(height: AppSpace.sm),
        if (_libraryTab == 'rhythms') ...[
          _rhythmsControls(context),
          const SizedBox(height: AppSpace.sm),
        ] else ...[
        if (hasSongs || _filtering) ...[
          LibraryFilterBar(model: model, onManageCategories: () => unawaited(_manageCategories())),
          const SizedBox(height: AppSpace.xs),
        ],
        // only the filters that can match something (none on an empty library)
        if (model.allKinds.isNotEmpty || model.favourites || model.source != null) Wrap(
          spacing: AppSpace.xs,
          runSpacing: AppSpace.xs,
          children: [
            if (model.hasFavourites || model.favourites) FilterChip(
              key: const ValueKey('filter-favourites'),
              visualDensity: VisualDensity.compact,
              avatar: const Icon(Icons.star_outline, size: 15),
              label: Text(tr('Favourites')),
              selected: model.favourites,
              onSelected: (v) => model.setFilter(favourites: v),
            ),
            for (final k in SourceKind.values)
              if (model.allKinds.contains(k) || model.source == k) FilterChip(
                key: ValueKey('filter-${k.name}'),
                visualDensity: VisualDensity.compact,
                avatar: Icon(sourceIcon(k), size: 15),
                label: Text(sourceLabel(k)),
                selected: model.source == k,
                onSelected: (v) => v ? model.setFilter(source: k) : model.setFilter(clearSource: true),
              ),
            for (final t in model.allTags.toList()..sort())
              FilterChip(
                key: ValueKey('filter-tag-$t'),
                visualDensity: VisualDensity.compact,
                avatar: const Icon(Icons.sell_outlined, size: 15),
                label: Text(t),
                selected: model.tag == t,
                onSelected: (v) => v ? model.setFilter(tag: t) : model.setFilter(clearTag: true),
              ),
          ],
        ),
        ],
        const SizedBox(height: AppSpace.md),
      ],
    );
  }

  static String _rhythmSourceLabel(RhythmSource s) => switch (s) {
    RhythmSource.builtin => tr('Built-in'),
    RhythmSource.song => tr('From song'),
    RhythmSource.ai => tr('Ask AI'),
    RhythmSource.web => tr('Web'),
    RhythmSource.file => tr('File'),
    RhythmSource.custom => tr('Custom'),
  };

  Widget _rhythmsControls(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Wrap(
          spacing: AppSpace.xs,
          runSpacing: AppSpace.xs,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            FilledButton.tonalIcon(
              key: const ValueKey('library-rhythm-open-studio'),
              onPressed: widget.onOpenRhythm,
              style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
              icon: const Icon(Icons.graphic_eq_rounded, size: 16),
              label: Text(tr('Open Rhythm Practice')),
            ),
            OutlinedButton.icon(
              key: const ValueKey('library-rhythm-ask-ai'),
              onPressed: model.aiPossible ? widget.onAskAiRhythm : null,
              style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
              icon: const Icon(Icons.auto_awesome_outlined, size: 16),
              label: Text(tr('Create with Ask AI')),
            ),
            OutlinedButton.icon(
              key: const ValueKey('library-rhythm-web-packs'),
              onPressed: () => unawaited(showWebRhythmPacksDialog(context, model)),
              style: OutlinedButton.styleFrom(visualDensity: VisualDensity.compact),
              icon: const Icon(Icons.cloud_download_outlined, size: 16),
              label: Text(tr('Web packs & import')),
            ),
          ],
        ),
        const SizedBox(height: AppSpace.xs),
        Wrap(
          spacing: AppSpace.xs,
          runSpacing: AppSpace.xs,
          children: [
            FilterChip(
              key: const ValueKey('rhythm-filter-favourites'),
              visualDensity: VisualDensity.compact,
              avatar: const Icon(Icons.star_outline, size: 15),
              label: Text(tr('Favourites')),
              selected: _rhythmFavOnly,
              onSelected: (v) => setState(() => _rhythmFavOnly = v),
            ),
            for (final src in RhythmSource.values)
              if (model.allRhythmPresets.any((p) => p.source == src) || _rhythmSourceFilter == src)
                FilterChip(
                  key: ValueKey('rhythm-filter-${src.id}'),
                  visualDensity: VisualDensity.compact,
                  label: Text(_rhythmSourceLabel(src)),
                  selected: _rhythmSourceFilter == src,
                  onSelected: (v) => setState(() => _rhythmSourceFilter = v ? src : null),
                ),
          ],
        ),
      ],
    );
  }

  Widget _rhythms(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final list = model.filteredRhythmPresets(
      query: search.text,
      source: _rhythmSourceFilter,
      favouritesOnly: _rhythmFavOnly,
    );
    if (list.isEmpty) {
      return SliverToBoxAdapter(
        child: Container(
          key: const ValueKey('rhythm-library-empty'),
          padding: const EdgeInsets.symmetric(vertical: AppSpace.xl, horizontal: AppSpace.lg),
          decoration: BoxDecoration(
            color: scheme.surfaceContainerLowest,
            borderRadius: BorderRadius.circular(corners(context)),
            border: Border.all(color: scheme.outlineVariant.withValues(alpha: .6)),
          ),
          child: Column(
            children: [
              Icon(Icons.graphic_eq_outlined, size: 32, color: scheme.onSurfaceVariant.withValues(alpha: .6)),
              const SizedBox(height: AppSpace.sm),
              Text(tr('No rhythm preset matches.'), style: text.titleSmall),
            ],
          ),
        ),
      );
    }
    return SliverList.builder(
      itemCount: list.length,
      itemBuilder: (_, i) {
        final preset = list[i];
        return Padding(
          padding: const EdgeInsets.only(bottom: AppSpace.sm),
          child: _RhythmRow(
            key: ValueKey('rhythm-row-${preset.id}'),
            preset: preset,
            sourceLabel: _rhythmSourceLabel(preset.source),
            onPractice: () {
              model.selectRhythm(preset);
              widget.onOpenRhythm?.call();
            },
            onFavourite: () => model.toggleRhythmFavourite(preset.id),
            onDuplicate: () {
              model.saveRhythmPreset(
                preset.copyWith(
                  id: model.rhythms.generateId(),
                  name: '${clipLine(preset.name, maxRhythmNameChars - 7)} (Copy)',
                  source: RhythmSource.custom,
                  addedAt: DateTime.now().toUtc(),
                ),
              );
            },
            onExport: () => model.exportRhythmPreset(preset),
            onDelete: preset.isBuiltIn ? null : () => model.deleteRhythmPreset(preset.id),
          ),
        );
      },
    );
  }

  /// The songs: the empty state, the flat list, or one card per group (all lazy slivers).
  Widget _songs(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final entries = model.entries;
    final filtering = _filtering;
    if (entries.isEmpty) {
      return SliverToBoxAdapter(
        child: Container(
            key: const ValueKey('library-empty'),
            padding: const EdgeInsets.symmetric(vertical: AppSpace.xl, horizontal: AppSpace.lg),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerLowest,
              borderRadius: BorderRadius.circular(corners(context)),
              border: Border.all(color: scheme.outlineVariant.withValues(alpha: .6)),
            ),
            child: Column(
              children: [
                Icon(Icons.music_note_outlined, size: 32, color: scheme.onSurfaceVariant.withValues(alpha: .6)),
                const SizedBox(height: AppSpace.sm),
                Text(filtering ? tr('No song matches.') : tr('No songs yet.'), style: text.titleSmall),
                const SizedBox(height: AppSpace.xs),
                Text(
                  filtering ? tr('Clear the search or the filters to see all songs.') : (model.aiPossible ? tr('Drop an audio file above, paste a YouTube link or a chord sheet, or ask the AI.') : tr('Drop an audio file above, or paste a YouTube link or a chord sheet.')),
                  style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  textAlign: TextAlign.center,
                ),
                if (!filtering) ...[
                  const SizedBox(height: AppSpace.md),
                  Wrap(
                    spacing: AppSpace.sm,
                    runSpacing: AppSpace.sm,
                    alignment: WrapAlignment.center,
                    children: [
                      FilledButton.icon(
                        key: const ValueKey('empty-starter-song'),
                        onPressed: model.busy
                            ? null
                            : () => unawaited(
                                model.importText(
                                  '{title: Campfire Acoustic}\n'
                                  '{artist: Starter Song}\n'
                                  '{tempo: 96}\n'
                                  '{key: G}\n'
                                  '{start_of_verse: Verse 1}\n'
                                  '[G]Four easy chords to [D]warm up your hands,\n'
                                  '[Em]Smooth transitions and [C]steady rhythm bands.\n'
                                  '{end_of_verse}\n'
                                  '{start_of_chorus: Chorus}\n'
                                  '[G]Strum along with the [D]Guitar Griffe line,\n'
                                  '[Em]Capo or transpose [C]anytime.\n'
                                  '{end_of_chorus}\n',
                                ),
                              ),
                        icon: const Icon(Icons.play_arrow_rounded, size: 18),
                        label: Text(tr('Load starter song')),
                      ),
                      if (widget.onOpenFile != null)
                        OutlinedButton.icon(
                          key: const ValueKey('empty-open-file'),
                          onPressed: () => unawaited(widget.onOpenFile!()),
                          icon: const Icon(Icons.folder_open_outlined, size: 18),
                          label: Text(tr('Choose a file')),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
      );
    }
    final naming = namingOf(widget.settings['note_names'] as String?);
    Widget row(LibraryEntry e) => SongRow(
      key: ValueKey('song-${e.id}'),
      entry: e,
      noteNames: naming,
      categories: [for (final id in e.categories) ?model.categoryById(id)],
      onOpen: () => widget.onOpen(e.id, Section.sheet),
      onPractice: () => widget.onOpen(e.id, Section.practice),
      onAction: (a) => _action(e, a),
      onFavourite: () => model.toggleFavourite(e.id),
    );
    if (model.groupBy == LibraryGroupBy.none) {
      return SliverList.builder(
        itemCount: entries.length,
        itemBuilder: (_, i) => Padding(padding: const EdgeInsets.only(bottom: AppSpace.sm), child: row(entries[i])),
      );
    }
    final groups = model.groups;
    return SliverList.builder(
      itemCount: groups.length,
      itemBuilder: (_, i) {
        final g = groups[i];
        return Padding(
          padding: const EdgeInsets.only(bottom: AppSpace.md),
          child: GroupCard(
            key: ValueKey('group-card-${g.collapseKey}'),
            group: g,
            collapsed: model.isCollapsed(g),
            onToggle: () => model.toggleGroup(g),
            rowBuilder: row,
          ),
        );
      },
    );
  }

  Future<void> _action(LibraryEntry e, String action) async {
    switch (action) {
      case 'open':
        await widget.onOpen(e.id, Section.sheet);
      case 'practice':
        await widget.onOpen(e.id, Section.practice);
      case 'extract-rhythm':
        final preset = model.extractRhythmFromSong(e.id, openRhythmPage: false);
        if (preset != null) widget.onOpenRhythm?.call();
      case 'open-video':
        final url = e.source.url?.trim();
        if (url != null && url.isNotEmpty) {
          final opened = await model.services.openUri(url);
          if (!opened) model.notice(tr('The browser could not be opened.'));
        }
      case 'rename':
        final r = await showDialog<(String, String)>(context: context, builder: (_) => RenameDialog(title: e.title, artist: e.artist));
        if (r != null && r.$1.trim().isNotEmpty) model.rename(e.id, r.$1, r.$2);
      case 'tags':
        if (!mounted) return;
        final t = await askText(context, title: tr('Tags'), label: tr('Tags, separated by commas'), initial: e.tags.join(', '), hint: tr('For example: campfire, easy, to learn'));
        if (t != null) model.setTags(e.id, t.split(','));
      case 'style':
        final st = await showDialog<String>(context: context, builder: (_) => StyleDialog(style: e.style));
        if (st != null) model.setStyle(e.id, st.isEmpty ? null : st);
      case 'categories':
        final ids = await showDialog<List<String>>(
          context: context,
          builder: (_) => CategoriesDialog(categories: model.categories, selected: e.categories, onCreate: (n) => model.addCategory(n)),
        );
        if (ids != null) model.setCategories(e.id, ids);
      case 'favourite':
        model.toggleFavourite(e.id);
      case 'reanalyse':
        // a hand-edited sheet: keep it (timing, key and solos only) or replace it
        bool? replace;
        if (model.sheetEdited(e.id)) {
          replace = await showDialog<bool>(context: context, builder: (_) => const ReplaceSheetDialog());
          if (replace == null || !mounted) return;
        }
        await model.reanalyse(e.id, replaceSheet: replace);
      case 'remove-audio':
        if (!mounted) return;
        final ok = await showDialog<bool>(context: context, builder: (_) => RemoveAudioDialog(title: e.title, bytes: model.audioBytes(e.id)));
        if (ok == true) model.removeAudio(e.id);
      case 'export-notes':
        await model.open(e.id);
        if (!mounted || model.currentId != e.id) return;
        await chooseNotesInstrument(context, model, widget.settings);
      case 'export':
        await model.open(e.id);
        if (!mounted) return;
        await exportSheet(context, model, widget.settings);
      case 'delete':
        model.delete(e.id);
    }
  }
}

/// One saved song: tinted source badge, title, clean meta pills, one-click Practice, ★, menu.
class SongRow extends StatelessWidget {
  const SongRow({
    super.key,
    required this.entry,
    required this.noteNames,
    required this.onOpen,
    required this.onPractice,
    required this.onAction,
    required this.onFavourite,
    this.categories = const [],
  });
  final LibraryEntry entry;
  final NoteNaming noteNames;

  /// The song's categories that exist (unknown ids are not shown).
  final List<LibraryCategory> categories;
  final VoidCallback onOpen, onPractice, onFavourite;
  final ValueChanged<String> onAction;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final e = entry;
    final facts = [
      if (e.artist.isNotEmpty) e.artist,
      if (e.style != null) styleLabel(e.style!),
      if (e.durationSeconds != null) durationLabel(e.durationSeconds!),
      if (e.key != null) trf('Key {0}', [keyName(e.key, noteNames)]),
      if (e.capo > 0) trf('Capo {0}', [e.capo]),
      if (e.hasAudio) tr('audio kept'),
    ];
    final videoUrl = e.source.url?.trim();
    final parsedVideo = videoUrl == null || videoUrl.isEmpty ? null : Uri.tryParse(videoUrl);
    final hasVideoUrl = parsedVideo != null && (parsedVideo.scheme == 'https' || parsedVideo.scheme == 'http');
    return Material(
      color: scheme.surfaceContainerLow,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(corners(context)), side: BorderSide(color: scheme.outlineVariant)),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpace.md, vertical: AppSpace.md),
          child: LayoutBuilder(
            builder: (context, box) {
              final compact = box.maxWidth < 360 * MediaQuery.textScalerOf(context).scale(1);
              return Row(
                children: [
                  if (!compact) ...[
                    Tooltip(
                      message: sourceLabel(e.source.kind),
                      child: Container(
                        width: 40,
                        height: 40,
                        decoration: BoxDecoration(
                          color: scheme.primary.withValues(alpha: .12),
                          borderRadius: BorderRadius.circular(cornerSizes(context).control),
                        ),
                        child: Icon(sourceIcon(e.source.kind), size: 22, color: scheme.primary),
                      ),
                    ),
                    const SizedBox(width: AppSpace.md),
                  ],
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Tooltip(
                          message: [e.title.isEmpty ? tr('Untitled') : e.title, if (e.artist.isNotEmpty) e.artist].join(' — '),
                          waitDuration: const Duration(milliseconds: 600),
                          child: Text(e.title.isEmpty ? tr('Untitled') : e.title, style: text.bodyLarge?.copyWith(fontWeight: FontWeight.w600), maxLines: 1, overflow: TextOverflow.ellipsis),
                        ),
                        if (facts.isNotEmpty) ...[
                          const SizedBox(height: 2),
                          Text(facts.join(' · '), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant), maxLines: 1, overflow: TextOverflow.ellipsis),
                        ],
                        if (e.tags.isNotEmpty || categories.isNotEmpty) ...[
                          const SizedBox(height: AppSpace.xs),
                          Wrap(
                            spacing: AppSpace.xs,
                            runSpacing: AppSpace.xs,
                            children: [
                              for (final c in categories)
                                Container(
                                  key: ValueKey('song-category-${e.id}-${c.id}'),
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                  decoration: BoxDecoration(
                                    border: Border.all(color: categoryColor(c, scheme).withValues(alpha: .7)),
                                    borderRadius: BorderRadius.circular(cornerSizes(context).small),
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [CategoryDot(category: c, size: 7), const SizedBox(width: 4), Flexible(child: Text(c.name, style: text.labelSmall, maxLines: 1, overflow: TextOverflow.ellipsis))],
                                  ),
                                ),
                              for (final t in e.tags)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                                  decoration: BoxDecoration(color: scheme.secondaryContainer, borderRadius: BorderRadius.circular(cornerSizes(context).small)),
                                  child: Text(t, style: text.labelSmall),
                                ),
                            ],
                          ),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(width: AppSpace.sm),
                  if (compact)
                    IconButton.filledTonal(
                      key: ValueKey('practice-${e.id}'),
                      tooltip: tr('Practice'),
                      onPressed: onPractice,
                      icon: const Icon(Icons.play_arrow, size: 18),
                    )
                  else
                    FilledButton.tonalIcon(
                      key: ValueKey('practice-${e.id}'),
                      onPressed: onPractice,
                      style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                      icon: const Icon(Icons.play_arrow, size: 18),
                      label: Text(tr('Practice')),
                    ),
                  IconButton(
                    key: ValueKey('fav-${e.id}'),
                    tooltip: e.favourite ? tr('Remove from favourites') : tr('Add to favourites'),
                    icon: Icon(e.favourite ? Icons.star : Icons.star_outline, color: e.favourite ? markColors(context).fresh : null),
                    onPressed: onFavourite,
                  ),
                  PopupMenuButton<String>(
                    key: ValueKey('menu-${e.id}'),
                    tooltip: tr('More'),
                    onSelected: onAction,
                    itemBuilder: (_) {
                      final canReanalyse = e.hasAudio ||
                          (e.source.kind == SourceKind.youtube && hasVideoUrl) ||
                          (e.source.kind == SourceKind.file && (e.source.originalPath?.trim().isNotEmpty ?? false));
                      return [
                        _item('open', Icons.article_outlined, tr('Open sheet')),
                        _item('practice', Icons.play_circle_outline, tr('Practice')),
                        if (e.hasAudio) _item('extract-rhythm', Icons.graphic_eq_outlined, tr('Extract rhythm preset')),
                        if (canReanalyse) _item('reanalyse', Icons.refresh, tr('Find the chords again')),
                        if (hasVideoUrl) _item('open-video', Icons.smart_display_outlined, tr('Open original video')),
                        const PopupMenuDivider(),
                        _item('rename', Icons.drive_file_rename_outline, tr('Rename…')),
                        _item('tags', Icons.sell_outlined, tr('Tags…')),
                        _item('style', Icons.music_note_outlined, tr('Style…')),
                        _item('categories', Icons.label_outline, tr('Categories…')),
                        _item('favourite', e.favourite ? Icons.star : Icons.star_outline, e.favourite ? tr('Remove from favourites') : tr('Add to favourites')),
                        if (e.hasAudio) _item('remove-audio', Icons.music_off_outlined, tr('Remove audio, keep sheet')),
                        _item('export', Icons.picture_as_pdf_outlined, tr('Export PDF and ChordPro')),
                        if (e.hasAudio) _item('export-notes', Icons.queue_music_outlined, tr('Export notes PDF…')),
                        const PopupMenuDivider(),
                        PopupMenuItem(
                          key: const ValueKey('menu-delete'),
                          value: 'delete',
                          child: Row(children: [Icon(Icons.delete_outline, size: 18, color: scheme.error), const SizedBox(width: AppSpace.sm), Flexible(child: Text(tr('Delete'), style: TextStyle(color: scheme.error)))]),
                        ),
                      ];
                    },
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }

  PopupMenuItem<String> _item(String value, IconData icon, String label) => PopupMenuItem(
    key: ValueKey('menu-$value'),
    value: value,
    child: Row(children: [Icon(icon, size: 18), const SizedBox(width: AppSpace.sm), Flexible(child: Text(label, overflow: TextOverflow.ellipsis))]),
  );
}

class _RhythmRow extends StatelessWidget {
  const _RhythmRow({
    super.key,
    required this.preset,
    required this.sourceLabel,
    required this.onPractice,
    required this.onFavourite,
    required this.onDuplicate,
    required this.onExport,
    this.onDelete,
  });

  final RhythmPreset preset;
  final String sourceLabel;
  final VoidCallback onPractice;
  final VoidCallback onFavourite;
  final VoidCallback onDuplicate;
  final VoidCallback onExport;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final r = cornerSizes(context).control;
    return Material(
      color: scheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(r),
      child: InkWell(
        onTap: onPractice,
        borderRadius: BorderRadius.circular(r),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: AppSpace.md, vertical: AppSpace.sm),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(r),
            border: Border.all(color: scheme.outlineVariant.withValues(alpha: .7)),
          ),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: scheme.primary.withValues(alpha: .14),
                  borderRadius: BorderRadius.circular(r * 0.75),
                  border: Border.all(color: scheme.primary.withValues(alpha: .42)),
                ),
                alignment: Alignment.center,
                child: Text(
                  preset.timeSignatureLabel,
                  style: text.titleSmall?.copyWith(
                    color: scheme.primary,
                    fontWeight: FontWeight.w800,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
              const SizedBox(width: AppSpace.md),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      preset.name,
                      style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Wrap(
                      spacing: AppSpace.xs,
                      runSpacing: 2,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          '${preset.bpm.round()} BPM · ${preset.style} · $sourceLabel',
                          style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                        ),
                        if (preset.strumSummary.isNotEmpty)
                          Text(
                            preset.strumSummary,
                            style: text.labelSmall?.copyWith(fontFamily: 'monospace', color: scheme.onSurfaceVariant),
                          ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    SizedBox(
                      height: 16,
                      width: 180,
                      child: CustomPaint(
                        painter: RhythmMiniStripPainter(preset: preset, scheme: scheme),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppSpace.sm),
              FilledButton.tonalIcon(
                key: ValueKey('practice-rhythm-${preset.id}'),
                onPressed: onPractice,
                style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
                icon: const Icon(Icons.play_arrow, size: 18),
                label: Text(tr('Practice')),
              ),
              IconButton(
                key: ValueKey('fav-rhythm-${preset.id}'),
                tooltip: preset.favourite ? tr('Remove from favourites') : tr('Add to favourites'),
                icon: Icon(
                  preset.favourite ? Icons.star : Icons.star_outline,
                  color: preset.favourite ? markColors(context).fresh : null,
                ),
                onPressed: onFavourite,
              ),
              PopupMenuButton<String>(
                key: ValueKey('menu-rhythm-${preset.id}'),
                tooltip: tr('More'),
                onSelected: (v) {
                  switch (v) {
                    case 'practice':
                      onPractice();
                    case 'duplicate':
                      onDuplicate();
                    case 'export':
                      onExport();
                    case 'delete':
                      onDelete?.call();
                  }
                },
                itemBuilder: (_) => [
                  PopupMenuItem(value: 'practice', child: Text(tr('Practice'))),
                  PopupMenuItem(value: 'duplicate', child: Text(tr('Duplicate'))),
                  PopupMenuItem(value: 'export', child: Text(tr('Export JSON'))),
                  if (onDelete != null) ...[
                    const PopupMenuDivider(),
                    PopupMenuItem(
                      value: 'delete',
                      child: Text(tr('Delete'), style: TextStyle(color: scheme.error)),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class RenameDialog extends StatefulWidget {
  const RenameDialog({super.key, required this.title, required this.artist});
  final String title, artist;
  @override
  State<RenameDialog> createState() => _RenameDialogState();
}

class _RenameDialogState extends State<RenameDialog> {
  late final title = TextEditingController(text: widget.title);
  late final artist = TextEditingController(text: widget.artist);

  @override
  void dispose() {
    title.dispose();
    artist.dispose();
    super.dispose();
  }

  void _done() => Navigator.pop(context, (title.text, artist.text));

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('Rename')),
    content: SizedBox(
      width: 400,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(key: const ValueKey('rename-title'), controller: title, autofocus: true, decoration: InputDecoration(labelText: tr('Title'))),
          const SizedBox(height: AppSpace.md),
          TextField(key: const ValueKey('rename-artist'), controller: artist, decoration: InputDecoration(labelText: tr('Artist')), onSubmitted: (_) => _done()),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Cancel'))),
      FilledButton(key: const ValueKey('rename-ok'), onPressed: _done, child: Text(tr('Save'))),
    ],
  );
}

/// A chord sheet pasted or typed: ChordPro or chords over lyrics.
class PasteChordsDialog extends StatefulWidget {
  const PasteChordsDialog({super.key});
  @override
  State<PasteChordsDialog> createState() => _PasteChordsDialogState();
}

class _PasteChordsDialogState extends State<PasteChordsDialog> {
  final text = TextEditingController();

  @override
  void dispose() {
    text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('Paste chords')),
    content: SizedBox(
      width: 560,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(tr('ChordPro ([G]inline chords) or chords on their own line above the words, as on chord websites.'), style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: AppSpace.md),
          TextField(
            key: const ValueKey('paste-text'),
            controller: text,
            autofocus: true,
            minLines: 10,
            maxLines: 16,
            style: TextStyle(fontFamily: monoFont(context)),
          ),
        ],
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Cancel'))),
      FilledButton(key: const ValueKey('paste-ok'), onPressed: () => Navigator.pop(context, text.text), child: Text(tr('Open in the editor'))),
    ],
  );
}

/// "Find the chords again" on a hand-edited sheet: keep it (only timing, key and solos are new)
/// or replace it with a new sheet from the recording. true: replace, false: keep, null: cancel.
class ReplaceSheetDialog extends StatelessWidget {
  const ReplaceSheetDialog({super.key});
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(tr('Replace your edited chords?')),
    content: SizedBox(
      width: 440,
      child: Text(tr('This sheet was edited. Finding the chords again makes a new sheet from the recording. Keep your sheet and only update the timing, key and solos, or replace it?')),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Cancel'))),
      OutlinedButton(key: const ValueKey('reanalyse-replace'), onPressed: () => Navigator.pop(context, true), child: Text(tr('Replace the sheet'))),
      FilledButton(key: const ValueKey('reanalyse-keep'), onPressed: () => Navigator.pop(context, false), child: Text(tr('Keep my sheet'))),
    ],
  );
}

/// "Remove audio, keep sheet" cannot be undone: it asks first, with the room it frees.
class RemoveAudioDialog extends StatelessWidget {
  const RemoveAudioDialog({super.key, required this.title, required this.bytes});
  final String title;
  final int bytes;
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(trf('Remove the audio of “{0}”?', [title.isEmpty ? tr('Untitled') : title])),
    content: SizedBox(
      width: 440,
      child: Text(trf('The sheet stays, and {0} are freed. Practice then plays a click track, and “Find the chords again” needs the original file or link. This cannot be undone.', [sizeLabel(bytes)])),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr('Cancel'))),
      FilledButton(
        key: const ValueKey('remove-audio-ok'),
        style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error, foregroundColor: Theme.of(context).colorScheme.onError),
        onPressed: () => Navigator.pop(context, true),
        child: Text(tr('Remove audio')),
      ),
    ],
  );
}
