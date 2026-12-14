// Copyright 2026 Kenny Root
// SPDX-License-Identifier: Apache-2.0

import 'package:flutter/material.dart';
import '../main.dart' show showErrorDetails;
import '../tilde_design.dart';
import '../tilde_controls.dart';
import 'file_job_queue.dart';
import 'sftp_file_operations.dart';
import 'package:dartssh2/dartssh2.dart' show SftpStatusCode, SftpStatusError;
import 'transfer_progress.dart';
import 'transfer.dart';
import '../l10n/strings.dart';

class FileQueuePanel extends StatefulWidget {
  const FileQueuePanel({
    super.key,
    required this.queue,
    required this.onRetry,
    this.fullPage = false,
    this.connected = true,
  });
  static Future<void> show(
    BuildContext context,
    FileJobQueue queue,
    Future<void> Function(FileJob, BuildContext) retry,
  ) => Navigator.push<void>(
    context,
    MaterialPageRoute(
      builder: (c) => Scaffold(
        appBar: AppBar(title: Text(c.l10n.transferQueue)),
        body: FileQueuePanel(queue: queue, fullPage: true, onRetry: retry),
      ),
    ),
  );

  final FileJobQueue queue;
  final Future<void> Function(FileJob, BuildContext) onRetry;
  final bool fullPage;
  final bool connected;
  @override
  State<FileQueuePanel> createState() => _FileQueuePanelState();
}

class _FileQueuePanelState extends State<FileQueuePanel> {
  bool _expanded = false;
  FileJobState? _filter;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.queue,
    builder: (context, _) {
      final queue = widget.queue,
          pointer = tildePointer(context),
          expanded = widget.fullPage || _expanded;
      if (queue.jobs.isEmpty && !widget.fullPage) {
        return const SizedBox.shrink();
      }
      final active = queue.jobs
          .where((job) => job.state == FileJobState.running)
          .firstOrNull;
      final pending = queue.jobs
              .where((job) => job.state == FileJobState.pending)
              .length,
          failed = queue.jobs
              .where((job) => job.state == FileJobState.failed)
              .length,
          done = queue.jobs
              .where((job) => job.state == FileJobState.succeeded)
              .length;
      if (!pointer && !widget.fullPage) {
        if (active == null && pending == 0 && failed == 0) {
          return const SizedBox.shrink();
        }
        final total = active?.control.total;
        final name = active == null ? null : fileName(active.target);
        final progress = active == null || total == null || total == 0
            ? null
            : (100 * active.control.bytes / total).clamp(0, 100).floor();
        final failure = queue.jobs
            .where((job) => job.state == FileJobState.failed)
            .firstOrNull;
        final retry = active == null && failure?.retryable == true;
        final speed = active == null
            ? 0
            : transferBytesPerSecond(active.control, active.startedAt);
        final retryLabel = widget.connected
            ? context.l10n.retry
            : context.l10n.reconnectAndRetry;
        return ListTile(
          dense: true,
          leading: Icon(
            active == null && failure != null
                ? Icons.error_outline
                : Icons.sync,
          ),
          title: Text(
            name ??
                (failure == null
                    ? context.l10n.queued(pending.toString())
                    : '${context.l10n.failed(failed.toString())} · ${fileName(failure.target)}'),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          trailing: retry
              ? TextButton(
                  child: Text(retryLabel),
                  onPressed: () => widget.onRetry(failure!, context),
                )
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (speed > 0) Text('${formatBytes(speed.round())}/s · '),
                    if (progress != null) Text('$progress%'),
                    Tooltip(
                      message: context.l10n.expandTransferQueue,
                      child: const Icon(Icons.chevron_right),
                    ),
                  ],
                ),
          onTap: () => FileQueuePanel.show(context, queue, widget.onRetry),
        );
      }
      final parts = [
        if (active != null)
          context.l10n.active(
            (queue.jobs
                    .where((job) => job.state == FileJobState.running)
                    .length)
                .toString(),
          ),
        if (pending > 0) context.l10n.queued((pending).toString()),
        if (failed > 0) context.l10n.failed((failed).toString()),
        if (done > 0) context.l10n.completed((done).toString()),
        if (queue.jobs.any((job) => job.state == FileJobState.cancelled))
          context.l10n.cancelled(
            (queue.jobs
                    .where((job) => job.state == FileJobState.cancelled)
                    .length)
                .toString(),
          ),
      ];
      final summary = parts.isEmpty
          ? context.l10n.noTransfers
          : parts.join(' · ');
      final jobs = queue.jobs.reversed
          .where((job) => _filter == null || job.state == _filter)
          .toList();
      final rows = ListView.builder(
        shrinkWrap: !widget.fullPage,
        itemCount: jobs.length,
        itemBuilder: (context, index) {
          final job = jobs[index];
          final running = job.state == FileJobState.running;
          final state = switch (job.state) {
            FileJobState.pending => context.l10n.queued2,
            FileJobState.running =>
              job.control.paused
                  ? context.l10n.paused
                  : context.l10n.inProgress,
            FileJobState.succeeded => context.l10n.completed2,
            FileJobState.failed => context.l10n.failed2,
            FileJobState.cancelled => context.l10n.cancel,
          };
          final actions = Wrap(
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: 4,
            children: [
              if (running)
                TextButton(
                  onPressed: () {
                    job.control.paused
                        ? job.control.resume()
                        : job.control.pause();
                    queue.changed();
                  },
                  child: Text(
                    job.control.paused
                        ? context.l10n.continueAction
                        : context.l10n.paused,
                  ),
                ),
              if (running || job.state == FileJobState.pending)
                IconButton(
                  tooltip: context.l10n.cancelOperation,
                  onPressed: () => queue.cancel(job),
                  icon: const Icon(Icons.close),
                ),
              if (job.state == FileJobState.succeeded && job.reveal != null)
                TextButton(
                  onPressed: () async {
                    try {
                      await job.reveal!();
                    } catch (error) {
                      if (context.mounted) {
                        await showErrorDetails(context, error);
                      }
                    }
                  },
                  child: Text(context.l10n.openFolder),
                ),
              if (job.retryable &&
                  (job.state == FileJobState.failed ||
                      job.state == FileJobState.cancelled))
                TextButton(
                  onPressed: () => widget.onRetry(job, context),
                  child: Text(context.l10n.retry),
                ),
              if (job.error != null)
                TextButton(
                  child: Text(context.l10n.details),
                  onPressed: () => showErrorDetails(
                    context,
                    job.error!,
                    summary: context.l10n.couldNotComplete(
                      (job.label).toString(),
                    ),
                    target: job.target,
                    retry: job.retryable
                        ? () => widget.onRetry(job, context)
                        : null,
                  ),
                ),
            ],
          );
          final name = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                job.deletion != null && job.state == FileJobState.failed
                    ? context.l10n.delete
                    : job.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              tildePathText(
                job.target,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  fontFamily: tildeMono,
                  fontFamilyFallback: tildeMonoFallback,
                ),
              ),
            ],
          );
          final status = Text(
            job.error == null
                ? state
                : job.deletion != null
                ? context.l10n.deleteInterrupted
                : fileFailureSummary(job.error!),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: job.error == null
                  ? null
                  : Theme.of(context).colorScheme.error,
            ),
          );
          final progress = running
              ? TransferProgress(
                  status: context.l10n.items2(
                    '${job.completedFiles}',
                    '${job.totalFiles}',
                    '',
                  ),
                  control: job.control,
                  startedAt: job.startedAt,
                )
              : const SizedBox.shrink();
          return LayoutBuilder(
            builder: (context, constraints) {
              final compact =
                  pointer &&
                  constraints.maxWidth >= 800 &&
                  MediaQuery.textScalerOf(context).scale(14) < 22;
              return Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 8,
                ),
                child: Column(
                  children: [
                    if (compact)
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.center,
                        children: [
                          Icon(
                            job.error != null
                                ? Icons.error_outline
                                : job.state == FileJobState.succeeded
                                ? Icons.check_circle_outline
                                : Icons.sync,
                            size: 22,
                            color: job.error != null
                                ? Theme.of(context).colorScheme.error
                                : Theme.of(
                                    context,
                                  ).colorScheme.onSurfaceVariant,
                          ),
                          const SizedBox(width: 10),
                          Expanded(flex: 3, child: name),
                          const SizedBox(width: 16),
                          Expanded(flex: 2, child: status),
                          const SizedBox(width: 16),
                          SizedBox(width: 200, child: progress),
                          const SizedBox(width: 12),
                          SizedBox(width: 170, child: actions),
                        ],
                      )
                    else
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          name,
                          const SizedBox(height: 4),
                          status,
                          actions,
                          progress,
                        ],
                      ),
                    const SizedBox(height: 8),
                    const Divider(height: 1),
                  ],
                ),
              );
            },
          );
        },
      );
      return Column(
        mainAxisSize: widget.fullPage ? MainAxisSize.max : MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (!widget.fullPage) const Divider(height: 1),
          ListTile(
            dense: pointer,
            title: Text(
              expanded
                  ? context.l10n.transferHeading
                  : context.l10n.transfer(summary),
            ),
            subtitle: !expanded && active != null
                ? Text(
                    '${active.label} · ${formatBytes(active.control.bytes)} / ${active.control.total == null ? context.l10n.checkingSize : formatBytes(active.control.total!)}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  )
                : null,
            onTap: () {
              if (pointer) {
                setState(() => _expanded = !expanded);
              } else {
                Navigator.push<void>(
                  context,
                  MaterialPageRoute(
                    builder: (_) => Scaffold(
                      appBar: AppBar(title: Text(context.l10n.transferQueue)),
                      body: FileQueuePanel(
                        queue: queue,
                        onRetry: widget.onRetry,
                        fullPage: true,
                      ),
                    ),
                  ),
                );
              }
            },
            trailing: Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 4,
              children: [
                if (expanded &&
                    queue.jobs.any(
                      (job) =>
                          job.state == FileJobState.succeeded ||
                          job.state == FileJobState.cancelled,
                    ))
                  TextButton(
                    onPressed: queue.clearFinished,
                    child: Text(context.l10n.clearCompleted),
                  ),
                if (!widget.fullPage)
                  IconButton(
                    tooltip: expanded
                        ? context.l10n.collapseTransferQueue
                        : context.l10n.expandTransferQueue,
                    onPressed: () {
                      if (pointer) {
                        setState(() => _expanded = !expanded);
                      } else {
                        Navigator.push<void>(
                          context,
                          MaterialPageRoute(
                            builder: (_) => Scaffold(
                              appBar: AppBar(
                                title: Text(context.l10n.transferQueue),
                              ),
                              body: FileQueuePanel(
                                queue: queue,
                                onRetry: widget.onRetry,
                                fullPage: true,
                              ),
                            ),
                          ),
                        );
                      }
                    },
                    icon: Icon(
                      expanded ? Icons.expand_more : Icons.expand_less,
                    ),
                  ),
              ],
            ),
          ),
          if (!expanded && active != null)
            LinearProgressIndicator(
              value: active.control.total == null
                  ? null
                  : active.control.total == 0
                  ? 1
                  : (active.control.bytes / active.control.total!).clamp(0, 1),
            ),
          if (expanded) ...[
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Row(
                children: [
                  for (final state in [
                    null,
                    for (final state in FileJobState.values)
                      if (queue.jobs.any((job) => job.state == state) ||
                          _filter == state)
                        state,
                  ])
                    Padding(
                      padding: const EdgeInsets.only(right: 8),
                      child: ChoiceChip(
                        showCheckmark: false,
                        selected: _filter == state,
                        label: Text(
                          '${switch (state) {
                            null => context.l10n.all,
                            FileJobState.pending => context.l10n.queued2,
                            FileJobState.running => context.l10n.progress,
                            FileJobState.succeeded => context.l10n.completed2,
                            FileJobState.failed => context.l10n.failed2,
                            FileJobState.cancelled => context.l10n.cancel,
                          }} ${queue.jobs.where((job) => state == null || job.state == state).length}',
                        ),
                        onSelected: (_) => setState(() => _filter = state),
                      ),
                    ),
                ],
              ),
            ),
            if (widget.fullPage)
              Expanded(child: rows)
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 240),
                child: rows,
              ),
          ],
        ],
      );
    },
  );
}

class FileDeleteReview extends StatelessWidget {
  const FileDeleteReview({super.key, required this.job});
  final FileJob job;
  @override
  Widget build(BuildContext context) {
    final plan = job.deletion!;
    final strings = context.l10n;
    final colors = Theme.of(context).colorScheme;
    final denied =
        job.error is SftpStatusError &&
        (job.error! as SftpStatusError).code == SftpStatusCode.permissionDenied;
    final entries = plan.status.entries.toList();
    final changed = entries.any(
      (e) => e.value == DeleteStatus.added || e.value == DeleteStatus.changed,
    );
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              changed ? strings.deleteFolderChanged : strings.deleteInterrupted,
              style: Theme.of(context).textTheme.titleLarge,
            ),
            const SizedBox(height: 10),
            if (job.error != null)
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (denied || changed)
                    Text(
                      denied
                          ? strings.deletePermissionSummary
                          : strings.deleteInterrupted,
                    ),
                  TextButton(
                    onPressed: () => showErrorDetails(
                      context,
                      job.error!,
                      target: plan.failedPath,
                      summary: strings.deleteInterrupted,
                    ),
                    child: Text(strings.details),
                  ),
                ],
              ),
            Flexible(
              child: ListView.builder(
                shrinkWrap: true,
                itemCount: entries.length,
                itemBuilder: (c, i) {
                  final item = entries[i];
                  final (icon, color, label) = switch (item.value) {
                    DeleteStatus.deleted => (
                      Icons.check_circle_outline,
                      colors.primary,
                      strings.deleteDone,
                    ),
                    DeleteStatus.failed => (
                      Icons.error_outline,
                      colors.error,
                      denied ? strings.deletePermission : strings.failed2,
                    ),
                    DeleteStatus.remaining => (
                      Icons.schedule,
                      colors.onSurfaceVariant,
                      strings.deletePending,
                    ),
                    DeleteStatus.added => (
                      Icons.insert_drive_file_outlined,
                      colors.onSurfaceVariant,
                      strings.newFile,
                    ),
                    DeleteStatus.changed => (
                      Icons.remove_circle_outline,
                      colors.onSurfaceVariant,
                      strings.deleteChanged,
                    ),
                  };
                  return ListTile(
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(icon, color: color),
                    title: tildePathText(
                      item.key,
                      style: Theme.of(c).textTheme.bodySmall,
                    ),
                    trailing: Text(
                      label,
                      style: TextStyle(
                        color: colors.onSurfaceVariant,
                        fontSize: 13,
                      ),
                    ),
                  );
                },
              ),
            ),
            const SizedBox(height: 12),
            if (plan.remaining > 0)
              FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(strings.deleteRemaining(plan.remaining.toString())),
              ),
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: Text(strings.stopDeleting),
            ),
          ],
        ),
      ),
    );
  }
}
