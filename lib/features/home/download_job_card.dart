import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/i18n/translator.dart';
import '../../core/models/download_status.dart';
import '../../core/theme/app_colors.dart';
import '../../core/utils/size_formatter.dart';
import '../../services/coordinator/download_job_models.dart';
import 'chunk_segmented_bar.dart';
import 'phase_label_helper.dart';

/// Progress card displaying thumbnail, multi-line title, chunk pipes, metrics, and controls.
class DownloadJobCard extends StatelessWidget {
  const DownloadJobCard({
    super.key,
    required this.job,
    required this.translator,
    required this.onPause,
    required this.onResume,
    required this.onCancel,
  });

  final DownloadJobState job;
  final AppTranslator translator;
  final VoidCallback onPause;
  final VoidCallback onResume;
  final VoidCallback onCancel;

  bool get _canPauseOrResume {
    if (job.status == DownloadStatus.paused || job.phase == DownloadPhase.paused) {
      return true;
    }
    if (job.phase == DownloadPhase.downloadingDirect) {
      return true;
    }
    final isMediaDownload = job.phase == DownloadPhase.downloadingVideo ||
        job.phase == DownloadPhase.downloadingAudio;
    return isMediaDownload && job.chunks.isNotEmpty;
  }

  @override
  Widget build(BuildContext context) {
    final tr = translator.tr;
    final badgeColor = PhaseLabelHelper.phaseColor(job.phase);
    final pct = (job.progress.clamp(0.0, 1.0) * 100).round();
    final isPaused = job.status == DownloadStatus.paused;
    final indeterminate = job.phase == DownloadPhase.probing ||
        (job.progress <= 0 && job.totalBytes <= 0 && !isPaused);

    return Card(
      key: Key('job_card_${job.id}'),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                _buildThumbnail(),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        job.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          height: 1.3,
                        ),
                      ),
                      const SizedBox(height: 5),
                      _buildBadgesRow(tr, badgeColor),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            ChunkSegmentedBar(
              key: Key('chunk_segmented_bar_${job.id}'),
              chunks: job.chunks,
              progress: job.progress,
              accentColor: badgeColor,
              isPaused: isPaused,
              indeterminate: indeterminate,
            ),
            const SizedBox(height: 8),
            _buildMetricsAndControls(tr, pct, isPaused),
            if (job.errorMessage != null &&
                job.errorMessage!.trim().isNotEmpty) ...<Widget>[
              const SizedBox(height: 4),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: Text(
                      job.errorMessage!,
                      maxLines: 4,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 11, color: AppColors.danger),
                    ),
                  ),
                  IconButton(
                    key: Key('job_copy_error_${job.id}'),
                    tooltip: tr('btn_copy'),
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                    icon: const Icon(Icons.copy_rounded, size: 16, color: AppColors.danger),
                    onPressed: () => Clipboard.setData(ClipboardData(text: job.errorMessage!)),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildThumbnail() {
    if (job.thumbnailUrl.isNotEmpty) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Image.network(
          job.thumbnailUrl,
          key: Key('job_thumb_${job.id}'),
          width: 58,
          height: 44,
          fit: BoxFit.cover,
          errorBuilder: (_, _, _) => _thumbPlaceholder(),
        ),
      );
    }
    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: _thumbPlaceholder(),
    );
  }

  Widget _thumbPlaceholder() {
    final cat = job.category.toLowerCase();
    final icon = cat == 'audio'
        ? Icons.music_note_rounded
        : (cat == 'video' ? Icons.movie_outlined : Icons.insert_drive_file_outlined);
    return Container(
      width: 58,
      height: 44,
      decoration: BoxDecoration(
        color: AppColors.bgSurface,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: AppColors.border),
      ),
      child: Icon(icon, size: 22, color: AppColors.accent),
    );
  }

  Widget _buildBadgesRow(
    String Function(String, {Map<String, String>? params}) tr,
    Color badgeColor,
  ) {
    final res = job.resolution?.trim() ?? '';
    final activeLanes = job.chunks.length > 1 && job.status == DownloadStatus.downloading;
    return Wrap(
      spacing: 6,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: <Widget>[
        _chip(label: tr(PhaseLabelHelper.phaseKey(job.phase)), color: badgeColor, bgAlpha: 0.14, borderAlpha: 0.4),
        if (res.isNotEmpty) _chip(label: res, color: AppColors.textSecondary, bgAlpha: 0.12, borderAlpha: 0.3),
        if (activeLanes)
          _chip(label: '${job.chunks.length}×', icon: Icons.bolt_rounded, color: AppColors.accent, bgAlpha: 0.14, borderAlpha: 0.4),
      ],
    );
  }

  Widget _chip({
    required String label,
    required Color color,
    required double bgAlpha,
    required double borderAlpha,
    IconData? icon,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: bgAlpha),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: color.withValues(alpha: borderAlpha)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (icon != null) ...<Widget>[Icon(icon, size: 11, color: color), const SizedBox(width: 2)],
          Flexible(
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(color: color, fontSize: 10.5, fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMetricsAndControls(
    String Function(String, {Map<String, String>? params}) tr,
    int pct,
    bool isPaused,
  ) {
    return Row(
      children: <Widget>[
        Expanded(
          child: Wrap(
            spacing: 10,
            runSpacing: 4,
            children: <Widget>[
              Text(
                '$pct%',
                style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
              ),
              Directionality(
                textDirection: TextDirection.ltr,
                child: Text(
                  job.totalBytes > 0
                      ? '${formatFileSize(job.downloadedBytes)} / ${formatFileSize(job.totalBytes)}'
                      : formatFileSize(job.downloadedBytes),
                  style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                ),
              ),
              Directionality(
                textDirection: TextDirection.ltr,
                child: Text(
                  formatSpeed(job.speedBytesPerSec),
                  style: const TextStyle(fontSize: 12, color: AppColors.accent),
                ),
              ),
              if (job.etaSeconds > 0)
                Directionality(
                  textDirection: TextDirection.ltr,
                  child: Text(
                    formatEta(job.etaSeconds),
                    style: const TextStyle(fontSize: 12, color: AppColors.textSecondary),
                  ),
                ),
            ],
          ),
        ),
        if (!job.status.isTerminal) ...<Widget>[
          if (_canPauseOrResume)
            IconButton(
              key: Key(isPaused ? 'job_resume_${job.id}' : 'job_pause_${job.id}'),
              tooltip: isPaused ? tr('btn_resume') : tr('btn_pause'),
              onPressed: isPaused ? onResume : onPause,
              icon: Icon(
                isPaused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                color: isPaused ? AppColors.success : AppColors.warning,
              ),
            ),
          IconButton(
            key: Key('job_cancel_${job.id}'),
            tooltip: tr('btn_cancel'),
            onPressed: onCancel,
            icon: const Icon(Icons.close_rounded, color: AppColors.danger),
          ),
        ],
      ],
    );
  }
}
