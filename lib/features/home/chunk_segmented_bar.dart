import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../core/models/download_chunk.dart';

/// Displays segmented multi-lane chunk pipes during Turbo downloads, or a clean dark bar otherwise.
class ChunkSegmentedBar extends StatelessWidget {
  const ChunkSegmentedBar({
    super.key,
    required this.chunks,
    required this.progress,
    required this.accentColor,
    required this.isPaused,
    required this.indeterminate,
  });

  final List<DownloadChunk> chunks;
  final double progress;
  final Color accentColor;
  final bool isPaused;
  final bool indeterminate;

  static int resolveTotalSpan(List<DownloadChunk> chunks) {
    var maxEnd = -1;
    for (final c in chunks) {
      if (c.endByte > maxEnd) maxEnd = c.endByte;
    }
    return maxEnd >= 0 ? maxEnd + 1 : 0;
  }

  @override
  Widget build(BuildContext context) {
    final totalSpan = resolveTotalSpan(chunks);
    final useSegmented = chunks.isNotEmpty && totalSpan > 0;

    if (!useSegmented) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: LinearProgressIndicator(
          minHeight: 8,
          value: indeterminate ? null : progress.clamp(0.0, 1.0),
          backgroundColor: const Color(0xFF1E293B),
          color: accentColor,
        ),
      );
    }

    return Container(
      height: 16,
      width: double.infinity,
      decoration: BoxDecoration(
        color: const Color(0xFF090E1A),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0xFF283548), width: 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: CustomPaint(
        size: const Size(double.infinity, 16),
        painter: _ChunkPipesPainter(
          chunks: chunks,
          totalSpan: totalSpan,
          isPaused: isPaused,
        ),
      ),
    );
  }
}

class _ChunkPipesPainter extends CustomPainter {
  const _ChunkPipesPainter({
    required this.chunks,
    required this.totalSpan,
    required this.isPaused,
  });

  final List<DownloadChunk> chunks;
  final int totalSpan;
  final bool isPaused;

  static const Color _slotBg = Color(0xFF1E293B);
  static const Color _dividerColor = Color(0xFF090E1A);
  static const Color _completedColor = Color(0xFF10B981);
  static const Color _pausedColor = Color(0xFFF59E0B);
  static const Color _activeColor = Color(0xFF38BDF8);
  static const Color _failedColor = Color(0xFFEF4444);

  @override
  void paint(Canvas canvas, Size size) {
    if (size.width <= 0 || size.height <= 0 || totalSpan <= 0) return;

    final slotPaint = Paint()..style = PaintingStyle.fill..color = _slotBg;
    final fillPaint = Paint()..style = PaintingStyle.fill;
    final sepPaint = Paint()
      ..color = _dividerColor
      ..strokeWidth = 1.5;

    final sorted = List<DownloadChunk>.from(chunks)
      ..sort((a, b) => a.startByte.compareTo(b.startByte));

    for (final c in sorted) {
      if (c.endByte < c.startByte) continue;
      final left = (c.startByte / totalSpan).clamp(0.0, 1.0) * size.width;
      final right = ((c.endByte + 1) / totalSpan).clamp(0.0, 1.0) * size.width;
      if (right > left) {
        canvas.drawRect(Rect.fromLTRB(left, 0, right, size.height), slotPaint);
      }

      final filledEnd = math.min(c.endByte + 1, c.startByte + c.downloadedBytes);
      final filledRight = (filledEnd / totalSpan).clamp(0.0, 1.0) * size.width;
      if (filledRight > left) {
        fillPaint.color = _colorForChunk(c);
        canvas.drawRect(
          Rect.fromLTRB(left, 0, filledRight, size.height),
          fillPaint,
        );
      }
    }

    for (final c in sorted) {
      if (c.endByte < c.startByte) continue;
      final left = (c.startByte / totalSpan).clamp(0.0, 1.0) * size.width;
      if (left > 0.5 && left < size.width - 0.5) {
        canvas.drawLine(Offset(left, 0), Offset(left, size.height), sepPaint);
      }
    }
  }

  Color _colorForChunk(DownloadChunk c) {
    if (c.status == ChunkStatus.completed) return _completedColor;
    if (c.status == ChunkStatus.failed) return _failedColor;
    if (isPaused) return _pausedColor;
    return _activeColor;
  }

  @override
  bool shouldRepaint(covariant _ChunkPipesPainter oldDelegate) {
    return oldDelegate.isPaused != isPaused ||
        oldDelegate.totalSpan != totalSpan ||
        oldDelegate.chunks != chunks;
  }
}
