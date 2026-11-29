// Shared card listing real, verified YouTube videos/streams to import alongside AI chord lookups.
import 'dart:async';

import 'package:flutter/material.dart';

import 'app_look.dart';
import 'core_bridge.dart';
import 'model.dart';
import 'theme.dart';

/// Displays real YouTube videos/streams for an AI-looked-up song (or Ask AI query) with
/// 1-click **Import** and **Open in browser** buttons.
class SuggestedVideosCard extends StatelessWidget {
  const SuggestedVideosCard({
    super.key,
    required this.model,
    this.queryFallback,
    this.forSongId,
  });

  final ChordsModel model;
  final String? queryFallback;
  final String? forSongId;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final r = corners(context);
    final matches = forSongId == null ? model.suggestedVideosForId == null : model.suggestedVideosForId == forSongId;
    final videos = matches ? model.suggestedVideos : const <YouTubeVideo>[];
    final searching = matches && model.searchingVideos;
    final searchError = matches ? model.videoSearchError : null;
    final effectiveQuery = ((matches ? model.suggestedVideosQuery : null) ?? queryFallback ?? '').trim();

    return Container(
      key: const ValueKey('suggested-videos-card'),
      padding: const EdgeInsets.all(AppSpace.md),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        borderRadius: BorderRadius.circular(r),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.smart_display_outlined, size: 18, color: scheme.primary),
              const SizedBox(width: AppSpace.sm),
              Expanded(
                child: Text(
                  tr('Videos & streams to import'),
                  style: text.titleSmall?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
              if (videos.isNotEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                  decoration: BoxDecoration(
                    color: scheme.primary.withValues(alpha: .12),
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    '${videos.length}',
                    style: text.labelSmall?.copyWith(
                      color: scheme.primary,
                      fontWeight: FontWeight.w700,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
              if (effectiveQuery.isNotEmpty) ...[
                const SizedBox(width: AppSpace.xs),
                IconButton(
                  key: const ValueKey('refresh-suggested-videos'),
                  tooltip: tr('Find videos & streams'),
                  visualDensity: VisualDensity.compact,
                  icon: searching
                      ? const SizedBox.square(dimension: 15, child: CircularProgressIndicator(strokeWidth: 1.8))
                      : const Icon(Icons.refresh_rounded, size: 18),
                  onPressed: searching
                      ? null
                      : () => unawaited(model.searchVideosForSong(effectiveQuery, forSongId: forSongId, force: true)),
                ),
              ],
            ],
          ),
          const SizedBox(height: 4),
          Text(
            tr('Import a recording to get the synced timeline, instruments and mute channels.'),
            style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
          if (searching && videos.isEmpty) ...[
            const SizedBox(height: AppSpace.sm),
            const LinearProgressIndicator(minHeight: 2),
            const SizedBox(height: AppSpace.xs),
            Text(
              tr('Searching for videos & streams…'),
              style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ] else if (searchError != null && videos.isEmpty) ...[
            const SizedBox(height: AppSpace.sm),
            Row(
              key: const ValueKey('suggested-videos-error'),
              children: [
                Icon(Icons.cloud_off_outlined, size: 17, color: scheme.error),
                const SizedBox(width: AppSpace.xs),
                Expanded(
                  child: Text(
                    searchError,
                    style: text.bodySmall?.copyWith(color: scheme.error),
                  ),
                ),
                if (effectiveQuery.isNotEmpty) ...[
                  const SizedBox(width: AppSpace.xs),
                  OutlinedButton.icon(
                    key: const ValueKey('retry-suggested-videos'),
                    style: const ButtonStyle(visualDensity: VisualDensity.compact),
                    onPressed: () => unawaited(model.searchVideosForSong(effectiveQuery, forSongId: forSongId, force: true)),
                    icon: const Icon(Icons.refresh_rounded, size: 16),
                    label: Text(tr('Retry')),
                  ),
                ],
              ],
            ),
          ] else if (videos.isEmpty) ...[
            const SizedBox(height: AppSpace.sm),
            Row(
              children: [
                Expanded(
                  child: Text(
                    tr('No videos found yet.'),
                    style: text.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
                if (effectiveQuery.isNotEmpty)
                  OutlinedButton.icon(
                    key: const ValueKey('retry-suggested-videos'),
                    style: const ButtonStyle(visualDensity: VisualDensity.compact),
                    onPressed: () => unawaited(model.searchVideosForSong(effectiveQuery, forSongId: forSongId, force: true)),
                    icon: const Icon(Icons.search_rounded, size: 16),
                    label: Text(tr('Find videos & streams')),
                  ),
              ],
            ),
          ] else ...[
            const SizedBox(height: AppSpace.sm),
            for (var i = 0; i < videos.length; i++) ...[
              if (i > 0) Divider(height: 1, color: scheme.outlineVariant.withValues(alpha: .6)),
              _VideoRow(model: model, video: videos[i]),
            ],
          ],
        ],
      ),
    );
  }
}

class _VideoRow extends StatelessWidget {
  const _VideoRow({required this.model, required this.video});
  final ChordsModel model;
  final YouTubeVideo video;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final text = Theme.of(context).textTheme;
    final existing = model.library.findByYouTubeUrl(video.url);
    final importingThis = model.importingVideoId == video.id;
    final subtitle = [
      if (video.channel.isNotEmpty) video.channel,
      if (video.durationText.isNotEmpty) video.durationText,
    ].join(' · ');

    return Padding(
      key: ValueKey('suggested-video-${video.id}'),
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Icon(
            existing != null ? Icons.check_circle_outline_rounded : Icons.play_circle_outline_rounded,
            size: 20,
            color: existing != null ? markColors(context).running : scheme.primary,
          ),
          const SizedBox(width: AppSpace.sm),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  video.title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: text.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
                ),
                if (subtitle.isNotEmpty)
                  Text(
                    subtitle,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(width: AppSpace.xs),
          IconButton(
            key: ValueKey('open-video-${video.id}'),
            tooltip: tr('Open in browser'),
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.open_in_new_rounded, size: 17),
            onPressed: () async {
              final opened = await model.services.openUri(video.url);
              if (!opened) model.notice(tr('The browser could not be opened.'));
            },
          ),
          const SizedBox(width: 2),
          FilledButton.tonalIcon(
            key: ValueKey('import-video-${video.id}'),
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
            ),
            onPressed: (model.busy && existing == null) ? null : () => unawaited(model.importSuggestedVideo(video)),
            icon: importingThis
                ? const SizedBox.square(dimension: 14, child: CircularProgressIndicator(strokeWidth: 1.8))
                : Icon(existing != null ? Icons.library_music_outlined : Icons.download_rounded, size: 16),
            label: Text(existing != null ? tr('Open') : tr('Import')),
          ),
        ],
      ),
    );
  }
}
