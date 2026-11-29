// The Library's filter drop-downs, group cards and the style / category dialogs
// (docs/library-groups.md).
import 'dart:async';

import 'package:flutter/material.dart';

import 'app_look.dart';
import 'core_bridge.dart';
import 'home.dart' show askText;
import 'labels.dart';
import 'model.dart';
import 'theme.dart';

/// The colours a category can have (null: the theme's accent), with their names.
List<(String?, String)> categoryColorChoices() => [
  (null, tr('Accent colour')),
  ('#e0a030', tr('Amber')),
  ('#e05a4f', tr('Red')),
  ('#e07ab0', tr('Pink')),
  ('#9a6fe0', tr('Purple')),
  ('#4f86e0', tr('Blue')),
  ('#3fb0bf', tr('Teal')),
  ('#4fae5f', tr('Green')),
  ('#9aa83f', tr('Olive')),
  ('#a5784f', tr('Brown')),
  ('#8a9099', tr('Grey')),
];

/// A category's colour (its own `#rrggbb`, else the accent).
Color categoryColor(LibraryCategory? c, ColorScheme scheme) {
  final hex = c?.color;
  if (hex == null || hex.length != 7) return scheme.primary;
  final v = int.tryParse(hex.substring(1), radix: 16);
  return v == null ? scheme.primary : Color(0xff000000 | v);
}

/// The coloured dot of a category.
class CategoryDot extends StatelessWidget {
  const CategoryDot({super.key, required this.category, this.size = 10});
  final LibraryCategory? category;
  final double size;
  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: BoxDecoration(color: categoryColor(category, Theme.of(context).colorScheme), shape: BoxShape.circle),
  );
}

/// "N songs".
String songCountLabel(int n) => n == 1 ? tr('1 song') : trf('{0} songs', [n]);

/// The name a group card shows ("No artist / No style / No category" for the songs without).
String groupTitle(LibraryGroup g) => switch (g.by) {
  LibraryGroupBy.artist => g.isNone ? tr('No artist') : g.name,
  LibraryGroupBy.style => g.isNone ? tr('No style') : styleLabel(g.name),
  LibraryGroupBy.category => g.isNone ? tr('No category') : g.name,
  LibraryGroupBy.none => '',
};

String groupByLabel(LibraryGroupBy by) => switch (by) {
  LibraryGroupBy.none => tr('None'),
  LibraryGroupBy.artist => tr('Artist'),
  LibraryGroupBy.style => tr('Style'),
  LibraryGroupBy.category => tr('Category'),
};

/// The Library's drop-downs: Artist, Style, Category (each All + the values with song counts)
/// and Group by.
class LibraryFilterBar extends StatelessWidget {
  const LibraryFilterBar({super.key, required this.model, required this.onManageCategories});
  final ChordsModel model;
  final VoidCallback onManageCategories;

  static const _manage = ':manage';

  @override
  Widget build(BuildContext context) {
    final artist = model.filterArtist == null ? null : model.artistFacet(model.filterArtist!);
    final style = model.filterStyle == null ? null : model.styleFacet(model.filterStyle!);
    final category = model.filterCategory == null ? null : model.categoryById(model.filterCategory!);
    return Wrap(
      spacing: AppSpace.xs,
      runSpacing: AppSpace.xs,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        _DropDown(
          key: const ValueKey('filter-artist'),
          icon: Icons.person_outline,
          label: tr('Artist'),
          value: artist?.name,
          items: () => [
            _allItem('artist', model.filterArtist == null),
            for (final f in model.artistValues) _valueItem('artist', f.key, Text(f.name, overflow: TextOverflow.ellipsis), f.count, model.filterArtist == f.key),
          ],
          onSelected: (v) => model.setArtistFilter(v.isEmpty ? null : v),
        ),
        _DropDown(
          key: const ValueKey('filter-style'),
          icon: Icons.music_note_outlined,
          label: tr('Style'),
          value: style == null ? null : styleLabel(style.name),
          items: () => [
            _allItem('style', model.filterStyle == null),
            for (final f in [...model.styleValues]..sort((a, b) => styleLabel(a.name).toLowerCase().compareTo(styleLabel(b.name).toLowerCase())))
              _valueItem('style', f.key, Text(styleLabel(f.name), overflow: TextOverflow.ellipsis), f.count, model.filterStyle == f.key),
          ],
          onSelected: (v) => model.setStyleFilter(v.isEmpty ? null : v),
        ),
        _DropDown(
          key: const ValueKey('filter-category'),
          icon: Icons.label_outline,
          label: tr('Category'),
          value: category?.name,
          dot: category,
          items: () => [
            _allItem('category', model.filterCategory == null),
            for (final f in model.categoryValues)
              _valueItem(
                'category',
                f.key,
                Row(children: [CategoryDot(category: model.categoryById(f.key)), const SizedBox(width: AppSpace.sm), Flexible(child: Text(f.name, overflow: TextOverflow.ellipsis))]),
                f.count,
                model.filterCategory == f.key,
              ),
            const PopupMenuDivider(),
            PopupMenuItem<String>(
              key: const ValueKey('manage-categories'),
              value: _manage,
              child: Row(children: [const Icon(Icons.tune, size: 18), const SizedBox(width: AppSpace.sm), Flexible(child: Text(tr('Manage categories…')))]),
            ),
          ],
          onSelected: (v) {
            if (v == _manage) {
              onManageCategories();
            } else {
              model.setCategoryFilter(v.isEmpty ? null : v);
            }
          },
        ),
        _DropDown(
          key: const ValueKey('library-group'),
          icon: Icons.view_agenda_outlined,
          label: tr('Group by'),
          value: model.groupBy == LibraryGroupBy.none ? null : groupByLabel(model.groupBy),
          showAll: false,
          items: () => [
            for (final g in LibraryGroupBy.values)
              CheckedPopupMenuItem<String>(key: ValueKey('group-${g.name}'), value: g.name, checked: model.groupBy == g, child: Text(groupByLabel(g))),
          ],
          onSelected: (v) => model.setGroupBy(LibraryGroupBy.parse(v)),
        ),
      ],
    );
  }

  static PopupMenuEntry<String> _allItem(String kind, bool checked) =>
      CheckedPopupMenuItem<String>(key: ValueKey('filter-$kind-all'), value: '', checked: checked, child: Text(tr('All')));

  static PopupMenuEntry<String> _valueItem(String kind, String key, Widget label, int count, bool checked) => CheckedPopupMenuItem<String>(
    key: ValueKey('filter-$kind-$key'),
    value: key,
    checked: checked,
    child: Row(
      children: [
        Expanded(child: label),
        const SizedBox(width: AppSpace.md),
        Text('$count', style: const TextStyle(fontFeatures: [FontFeature.tabularFigures()])),
      ],
    ),
  );
}

/// A chip-like button that opens a menu: "Artist: All".
class _DropDown extends StatelessWidget {
  const _DropDown({super.key, required this.icon, required this.label, required this.value, required this.items, required this.onSelected, this.dot, this.showAll = true});
  final IconData icon;
  final String label;
  final String? value;
  final LibraryCategory? dot;
  final bool showAll;
  /// The menu's entries, made when it opens (not on every rebuild of the Library).
  final List<PopupMenuEntry<String>> Function() items;
  final ValueChanged<String> onSelected;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final active = value != null;
    final shown = value ?? (showAll ? tr('All') : tr('None'));
    return PopupMenuButton<String>(
      tooltip: label,
      onSelected: onSelected,
      itemBuilder: (_) => items(),
      constraints: const BoxConstraints(minWidth: 220, maxWidth: 340),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 280),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: active ? scheme.secondaryContainer : null,
          borderRadius: BorderRadius.circular(cornerSizes(context).small),
          border: Border.all(color: active ? scheme.secondaryContainer : scheme.outlineVariant),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 15, color: active ? scheme.onSecondaryContainer : scheme.onSurfaceVariant),
            const SizedBox(width: 6),
            if (dot != null) ...[CategoryDot(category: dot, size: 8), const SizedBox(width: 5)],
            Flexible(
              child: Text(
                trf('{0}: {1}', [label, shown]),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: text.labelLarge?.copyWith(color: active ? scheme.onSecondaryContainer : null),
              ),
            ),
            Icon(Icons.arrow_drop_down, size: 18, color: scheme.onSurfaceVariant),
          ],
        ),
      ),
    );
  }
}

/// One group of songs: a header (name, count, collapse chevron) and its rows. With more than
/// [visibleRows] songs the rows scroll inside the card (built lazily), so the page stays short.
class GroupCard extends StatefulWidget {
  const GroupCard({super.key, required this.group, required this.collapsed, required this.onToggle, required this.rowBuilder});
  final LibraryGroup group;
  final bool collapsed;
  final VoidCallback onToggle;
  final Widget Function(LibraryEntry e) rowBuilder;

  /// Rows a card shows before it scrolls on its own.
  static const visibleRows = 8;

  /// The height of one song row with its gap (the inner scroll area is 8 of these).
  static const rowExtent = 78.0;

  @override
  State<GroupCard> createState() => _GroupCardState();
}

class _GroupCardState extends State<GroupCard> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final g = widget.group;
    final n = g.entries.length;
    final key = g.collapseKey;
    Widget row(int i) => Padding(padding: const EdgeInsets.only(bottom: AppSpace.sm), child: widget.rowBuilder(g.entries[i]));
    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(corners(context)),
        border: Border.all(color: scheme.outlineVariant.withValues(alpha: .8)),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Material(
            type: MaterialType.transparency,
            child: InkWell(
              key: ValueKey('group-$key'),
              onTap: widget.onToggle,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: AppSpace.md, vertical: AppSpace.sm),
                child: Row(
                  children: [
                    Icon(widget.collapsed ? Icons.chevron_right : Icons.expand_more, size: 20, color: scheme.onSurfaceVariant, semanticLabel: widget.collapsed ? tr('Show the songs') : tr('Hide the songs')),
                    const SizedBox(width: AppSpace.sm),
                    if (g.by == LibraryGroupBy.category && !g.isNone) ...[CategoryDot(category: g.category), const SizedBox(width: AppSpace.sm)],
                    Expanded(
                      child: Text(
                        groupTitle(g),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700, color: g.isNone ? scheme.onSurfaceVariant : null),
                      ),
                    ),
                    const SizedBox(width: AppSpace.sm),
                    Container(
                      key: ValueKey('group-count-$key'),
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(color: scheme.surfaceContainerHigh, borderRadius: BorderRadius.circular(999)),
                      child: Text('$n', style: text.labelSmall?.copyWith(color: scheme.onSurfaceVariant, fontFeatures: const [FontFeature.tabularFigures()])),
                    ),
                  ],
                ),
              ),
            ),
          ),
          if (!widget.collapsed)
            Padding(
              padding: const EdgeInsets.fromLTRB(AppSpace.sm, 0, AppSpace.sm, 0),
              child: n <= GroupCard.visibleRows
                  ? Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [for (var i = 0; i < n; i++) row(i)])
                  : SizedBox(
                      height: GroupCard.visibleRows * GroupCard.rowExtent * MediaQuery.textScalerOf(context).scale(1),
                      child: Scrollbar(
                        controller: _scroll,
                        thumbVisibility: true,
                        child: ListView.builder(
                          key: ValueKey('group-scroll-$key'),
                          controller: _scroll,
                          primary: false,
                          padding: const EdgeInsets.only(right: AppSpace.md),
                          itemCount: n,
                          itemBuilder: (_, i) => row(i),
                        ),
                      ),
                    ),
            ),
        ],
      ),
    );
  }
}

/// Style…: a built-in style, an own style, or None. Pops the style, `''` for none, null when
/// cancelled.
class StyleDialog extends StatefulWidget {
  const StyleDialog({super.key, required this.style});
  final String? style;
  @override
  State<StyleDialog> createState() => _StyleDialogState();
}

class _StyleDialogState extends State<StyleDialog> {
  late String? chosen = isBuiltInStyle(widget.style) ? widget.style : null;
  late final own = TextEditingController(text: isBuiltInStyle(widget.style) ? '' : (widget.style ?? ''));

  @override
  void dispose() {
    own.dispose();
    super.dispose();
  }

  void _done() {
    final typed = own.text.trim();
    Navigator.pop(context, typed.isNotEmpty ? typed : (chosen ?? ''));
  }

  void _pick(String? key) => setState(() {
    chosen = key;
    own.clear();
  });

  @override
  Widget build(BuildContext context) {
    final typed = own.text.trim().isNotEmpty;
    return AlertDialog(
      title: Text(tr('Style')),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: AppSpace.xs,
                runSpacing: AppSpace.xs,
                children: [
                  ChoiceChip(key: const ValueKey('style-none'), label: Text(tr('None')), selected: chosen == null && !typed, onSelected: (_) => _pick(null)),
                  for (final k in builtInStyles)
                    ChoiceChip(key: ValueKey('style-$k'), label: Text(styleLabel(k)), selected: chosen == k && !typed, onSelected: (_) => _pick(k)),
                ],
              ),
              const SizedBox(height: AppSpace.md),
              TextField(
                key: const ValueKey('style-own'),
                controller: own,
                maxLength: maxStyleChars,
                decoration: InputDecoration(labelText: tr('Your own style'), hintText: tr('For example: Bossa nova, Sea shanty, Musical')),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => _done(),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Cancel'))),
        FilledButton(key: const ValueKey('style-ok'), onPressed: _done, child: Text(tr('Save'))),
      ],
    );
  }
}

/// Categories…: a check list of the library's categories with "New category…" inline. Pops the
/// chosen ids, null when cancelled.
class CategoriesDialog extends StatefulWidget {
  const CategoriesDialog({super.key, required this.categories, required this.selected, required this.onCreate});
  final List<LibraryCategory> categories;
  final List<String> selected;

  /// Makes a new category (null when it can't be made).
  final LibraryCategory? Function(String name) onCreate;
  @override
  State<CategoriesDialog> createState() => _CategoriesDialogState();
}

class _CategoriesDialogState extends State<CategoriesDialog> {
  late final all = [...widget.categories];
  late final chosen = <String>{for (final id in widget.selected) if (widget.categories.any((c) => c.id == id)) id};
  final name = TextEditingController();

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  void _create() {
    final n = name.text.trim();
    if (n.isEmpty) return;
    final existing = all.where((c) => c.name.toLowerCase() == n.toLowerCase()).firstOrNull;
    final c = existing ?? widget.onCreate(n);
    if (c == null) return;
    setState(() {
      if (existing == null) all.add(c);
      if (chosen.length < maxSongCategories) chosen.add(c.id);
      name.clear();
    });
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    final full = chosen.length >= maxSongCategories;
    return AlertDialog(
      title: Text(tr('Categories')),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (all.isEmpty)
              Text(tr('No categories yet. Make the first one below.'), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant))
            else
              Flexible(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 320),
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final c in all)
                        CheckboxListTile(
                          key: ValueKey('category-check-${c.id}'),
                          dense: true,
                          controlAffinity: ListTileControlAffinity.leading,
                          value: chosen.contains(c.id),
                          onChanged: !chosen.contains(c.id) && full ? null : (v) => setState(() => v == true ? chosen.add(c.id) : chosen.remove(c.id)),
                          title: Row(children: [CategoryDot(category: c), const SizedBox(width: AppSpace.sm), Flexible(child: Text(c.name, overflow: TextOverflow.ellipsis))]),
                        ),
                    ],
                  ),
                ),
              ),
            if (full) Padding(padding: const EdgeInsets.only(top: AppSpace.xs), child: Text(trf('A song can be in at most {0} categories.', [maxSongCategories]), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant))),
            const SizedBox(height: AppSpace.md),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('category-new'),
                    controller: name,
                    maxLength: maxCategoryNameChars,
                    decoration: InputDecoration(labelText: tr('New category…'), counterText: ''),
                    onSubmitted: (_) => _create(),
                  ),
                ),
                const SizedBox(width: AppSpace.sm),
                OutlinedButton.icon(key: const ValueKey('category-new-add'), onPressed: _create, icon: const Icon(Icons.add, size: 18), label: Text(tr('Add'))),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('Cancel'))),
        FilledButton(key: const ValueKey('categories-ok'), onPressed: () => Navigator.pop(context, [for (final c in all) if (chosen.contains(c.id)) c.id]), child: Text(tr('Save'))),
      ],
    );
  }
}

/// Manage categories…: add, rename, colour, reorder and delete the library's categories.
class ManageCategoriesDialog extends StatefulWidget {
  const ManageCategoriesDialog({super.key, required this.model});
  final ChordsModel model;
  @override
  State<ManageCategoriesDialog> createState() => _ManageCategoriesDialogState();
}

class _ManageCategoriesDialogState extends State<ManageCategoriesDialog> {
  final name = TextEditingController();
  ChordsModel get model => widget.model;

  @override
  void dispose() {
    name.dispose();
    super.dispose();
  }

  void _add() {
    final n = name.text.trim();
    if (n.isEmpty) return;
    if (model.addCategory(n) != null) name.clear();
  }

  int _songs(String id) => model.categoryValues.where((f) => f.key == id).firstOrNull?.count ?? 0;

  Future<void> _rename(LibraryCategory c) async {
    final n = await askText(context, title: tr('Rename category'), label: tr('Name'), initial: c.name);
    if (n != null && n.trim().isNotEmpty && n.trim() != c.name) model.renameCategory(c.id, n);
  }

  Future<void> _delete(LibraryCategory c) async {
    final ok = await showDialog<bool>(context: context, builder: (_) => DeleteCategoryDialog(name: c.name, songs: _songs(c.id)));
    if (ok == true) model.deleteCategory(c.id);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: model,
    builder: (context, _) {
      final text = Theme.of(context).textTheme;
      final scheme = Theme.of(context).colorScheme;
      final cats = model.categories;
      return AlertDialog(
        key: const ValueKey('manage-categories-dialog'),
        title: Text(tr('Categories')),
        content: SizedBox(
          width: 520,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(tr('Sort your songs your way: campfire, wedding, to learn… A song can be in several categories.'), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
              const SizedBox(height: AppSpace.md),
              if (cats.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: AppSpace.md),
                  child: Text(tr('No categories yet.'), key: const ValueKey('manage-empty'), style: text.bodyMedium?.copyWith(color: scheme.onSurfaceVariant), textAlign: TextAlign.center),
                )
              else
                Flexible(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 380),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: cats.length,
                      itemBuilder: (_, i) => _row(context, cats[i], i, cats.length),
                    ),
                  ),
                ),
              const SizedBox(height: AppSpace.md),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('manage-new'),
                      controller: name,
                      maxLength: maxCategoryNameChars,
                      enabled: cats.length < maxCategories,
                      decoration: InputDecoration(labelText: tr('New category'), counterText: ''),
                      onSubmitted: (_) => _add(),
                    ),
                  ),
                  const SizedBox(width: AppSpace.sm),
                  FilledButton.tonalIcon(key: const ValueKey('manage-add'), onPressed: cats.length < maxCategories ? _add : null, icon: const Icon(Icons.add, size: 18), label: Text(tr('Add'))),
                ],
              ),
            ],
          ),
        ),
        actions: [FilledButton(key: const ValueKey('manage-done'), onPressed: () => Navigator.pop(context), child: Text(tr('Done')))],
      );
    },
  );

  Widget _row(BuildContext context, LibraryCategory c, int i, int count) {
    final text = Theme.of(context).textTheme;
    final scheme = Theme.of(context).colorScheme;
    return Padding(
      key: ValueKey('manage-row-${c.id}'),
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          PopupMenuButton<String>(
            key: ValueKey('category-color-${c.id}'),
            tooltip: tr('Colour'),
            onSelected: (v) => model.setCategoryColor(c.id, v.isEmpty ? null : v),
            itemBuilder: (_) => [
              for (final (hex, label) in categoryColorChoices())
                CheckedPopupMenuItem<String>(
                  key: ValueKey('color-${hex ?? 'accent'}'),
                  value: hex ?? '',
                  checked: c.color == hex,
                  child: Row(children: [CategoryDot(category: LibraryCategory(id: c.id, name: c.name, color: hex), size: 14), const SizedBox(width: AppSpace.sm), Flexible(child: Text(label))]),
                ),
            ],
            child: Padding(padding: const EdgeInsets.all(AppSpace.sm), child: CategoryDot(category: c, size: 16)),
          ),
          const SizedBox(width: AppSpace.xs),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(c.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: text.bodyMedium?.copyWith(fontWeight: FontWeight.w600)),
                Text(songCountLabel(_songs(c.id)), style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant)),
              ],
            ),
          ),
          IconButton(key: ValueKey('category-up-${c.id}'), tooltip: tr('Move up'), icon: const Icon(Icons.arrow_upward, size: 18), onPressed: i == 0 ? null : () => model.moveCategory(c.id, -1)),
          IconButton(key: ValueKey('category-down-${c.id}'), tooltip: tr('Move down'), icon: const Icon(Icons.arrow_downward, size: 18), onPressed: i == count - 1 ? null : () => model.moveCategory(c.id, 1)),
          IconButton(key: ValueKey('category-rename-${c.id}'), tooltip: tr('Rename…'), icon: const Icon(Icons.drive_file_rename_outline, size: 18), onPressed: () => unawaited(_rename(c))),
          IconButton(key: ValueKey('category-delete-${c.id}'), tooltip: tr('Delete'), icon: Icon(Icons.delete_outline, size: 18, color: scheme.error), onPressed: () => unawaited(_delete(c))),
        ],
      ),
    );
  }
}

/// Deleting a category asks first, saying how many songs lose it.
class DeleteCategoryDialog extends StatelessWidget {
  const DeleteCategoryDialog({super.key, required this.name, required this.songs});
  final String name;
  final int songs;
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(trf('Delete the category “{0}”?', [name])),
    content: SizedBox(
      width: 420,
      child: Text(
        key: const ValueKey('delete-category-text'),
        songs == 0
            ? tr('No song is in it. This cannot be undone.')
            : songs == 1
            ? tr('1 song loses this category; the song itself stays. This cannot be undone.')
            : trf('{0} songs lose this category; the songs themselves stay. This cannot be undone.', [songs]),
      ),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.pop(context, false), child: Text(tr('Cancel'))),
      FilledButton(
        key: const ValueKey('delete-category-ok'),
        style: FilledButton.styleFrom(backgroundColor: Theme.of(context).colorScheme.error, foregroundColor: Theme.of(context).colorScheme.onError),
        onPressed: () => Navigator.pop(context, true),
        child: Text(tr('Delete')),
      ),
    ],
  );
}
