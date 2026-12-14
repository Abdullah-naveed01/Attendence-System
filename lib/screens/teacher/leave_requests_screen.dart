import 'package:flutter/material.dart';

import '../../core/date_format.dart';
import '../../core/rpc_error.dart';
import '../../models/leave_request.dart';
import '../../services/leave_service.dart';
import '../../widgets/leave_status_chip.dart';

// Teacher (own courses) and admin (all courses): leave requests, Pending
// on top. Approve or Reject with an optional comment. The server decides
// what happens to the attendance and the message says so.
class LeaveRequestsScreen extends StatefulWidget {
  const LeaveRequestsScreen({super.key});

  @override
  State<LeaveRequestsScreen> createState() => _LeaveRequestsScreenState();
}

class _LeaveRequestsScreenState extends State<LeaveRequestsScreen> {
  final _service = LeaveService();

  bool _loading = true;
  String? _error;
  List<LeaveRequest> _requests = [];
  String? _busyId; // the request being approved / rejected

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = _requests.isEmpty;
      _error = null;
    });
    try {
      final list = await _service.getRequests();
      if (!mounted) return;
      setState(() {
        _requests = list;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = friendlyError(e);
        _loading = false;
      });
    }
  }

  // Asks for the optional comment, then sends the decision.
  Future<void> _review(LeaveRequest request, bool approve) async {
    final comment = await showDialog<String>(
      context: context,
      builder: (_) => _ReviewDialog(request: request, approve: approve),
    );
    if (comment == null || !mounted) return; // dialog closed

    setState(() => _busyId = request.id);
    final messenger = ScaffoldMessenger.of(context);
    try {
      final message = await _service.review(
        requestId: request.id,
        approve: approve,
        comment: comment.trim().isEmpty ? null : comment.trim(),
      );
      messenger.showSnackBar(SnackBar(
        backgroundColor: approve ? Colors.green : null,
        content: Text(message),
      ));
    } catch (e) {
      messenger.showSnackBar(SnackBar(
        backgroundColor: Colors.red,
        content: Text(friendlyError(e)),
      ));
    } finally {
      if (mounted) setState(() => _busyId = null);
      _load();
    }
  }

  @override
  Widget build(BuildContext context) {
    final pending = _requests.where((r) => r.isPending).length;
    return Scaffold(
      appBar: AppBar(
        title: Text(pending > 0 ? 'Leave Requests ($pending pending)' : 'Leave Requests'),
      ),
      body: _buildBody(),
    );
  }

  Widget _buildBody() {
    if (_loading) return const Center(child: CircularProgressIndicator());

    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, size: 60, color: Colors.red),
              const SizedBox(height: 12),
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              ElevatedButton(onPressed: _load, child: const Text('Retry')),
            ],
          ),
        ),
      );
    }

    return RefreshIndicator(
      onRefresh: _load,
      child: _requests.isEmpty
          ? ListView(
              children: const [
                Padding(
                  padding: EdgeInsets.all(32),
                  child: Text('No leave requests yet.', textAlign: TextAlign.center),
                ),
              ],
            )
          : ListView.builder(
              padding: const EdgeInsets.all(12),
              itemCount: _requests.length,
              itemBuilder: (_, i) => _requestCard(_requests[i]),
            ),
    );
  }

  Widget _requestCard(LeaveRequest request) {
    final comment = (request.teacherComment ?? '').trim();
    final busy = _busyId == request.id;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    request.studentDisplayName,
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.bold),
                  ),
                ),
                LeaveStatusChip(status: request.status),
              ],
            ),
            const SizedBox(height: 4),
            Text('${request.courseCode} - ${formatDate(request.date)}'),
            const SizedBox(height: 6),
            Text(request.reason),
            const SizedBox(height: 6),
            Text(
              'Requested ${formatPakistanDateTime(request.createdAt)}',
              style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
            ),
            if (request.reviewedAt != null)
              Text(
                '${request.statusLabel} by ${request.reviewedByName ?? '-'}, '
                '${formatPakistanDateTime(request.reviewedAt!)}',
                style: TextStyle(fontSize: 12, color: Colors.grey.shade600),
              ),
            if (comment.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text('Comment: $comment',
                  style: const TextStyle(fontStyle: FontStyle.italic)),
            ],
            if (request.isPending) ...[
              const SizedBox(height: 8),
              if (busy)
                const Align(
                  alignment: Alignment.centerRight,
                  child: SizedBox(
                      width: 24,
                      height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2)),
                )
              else
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    OutlinedButton.icon(
                      style: OutlinedButton.styleFrom(
                          foregroundColor: Colors.red),
                      icon: const Icon(Icons.close),
                      label: const Text('Reject'),
                      onPressed:
                          _busyId == null ? () => _review(request, false) : null,
                    ),
                    const SizedBox(width: 8),
                    ElevatedButton.icon(
                      icon: const Icon(Icons.check),
                      label: const Text('Approve'),
                      onPressed:
                          _busyId == null ? () => _review(request, true) : null,
                    ),
                  ],
                ),
            ],
          ],
        ),
      ),
    );
  }
}

// "Approve" / "Reject" with an optional comment.
// Returns the comment ('' = none), or null if the teacher closed it.
class _ReviewDialog extends StatefulWidget {
  final LeaveRequest request;
  final bool approve;
  const _ReviewDialog({required this.request, required this.approve});

  @override
  State<_ReviewDialog> createState() => _ReviewDialogState();
}

class _ReviewDialogState extends State<_ReviewDialog> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final r = widget.request;
    return AlertDialog(
      title: Text(widget.approve ? 'Approve leave?' : 'Reject leave?'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${r.studentDisplayName}\n${r.courseCode} - ${formatDate(r.date)}'),
          if (widget.approve) ...[
            const SizedBox(height: 8),
            const Text(
              'If the student is absent or not marked that day, the '
              'attendance becomes Excused. Present or Late is not changed.',
              style: TextStyle(fontSize: 12),
            ),
          ],
          const SizedBox(height: 12),
          TextField(
            controller: _controller,
            maxLength: 300,
            maxLines: 2,
            decoration: const InputDecoration(labelText: 'Comment (optional)'),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Back'),
        ),
        ElevatedButton(
          onPressed: () => Navigator.pop(context, _controller.text),
          child: Text(widget.approve ? 'Approve' : 'Reject'),
        ),
      ],
    );
  }
}
