import 'package:flutter/material.dart';

import '../../../core/network/cloud115_gateway.dart';
import '../../../core/network/open115_models.dart';

Future<({String cid, String name})?> showCloud115FolderPickerDialog(
  BuildContext context, {
  required Cloud115Gateway gateway,
  required String initialCid,
  required String initialName,
}) {
  return showDialog<({String cid, String name})>(
    context: context,
    builder: (_) => _Cloud115FolderPickerDialog(
      gateway: gateway,
      initialCid: initialCid,
      initialName: initialName,
    ),
  );
}

class _Cloud115FolderPickerDialog extends StatefulWidget {
  const _Cloud115FolderPickerDialog({
    required this.gateway,
    required this.initialCid,
    required this.initialName,
  });

  final Cloud115Gateway gateway;
  final String initialCid;
  final String initialName;

  @override
  State<_Cloud115FolderPickerDialog> createState() =>
      _Cloud115FolderPickerDialogState();
}

class _Cloud115FolderPickerDialogState
    extends State<_Cloud115FolderPickerDialog> {
  final List<({String cid, String name})> _stack = [(cid: '0', name: '根目录')];
  List<CloudFolder> _folders = const [];
  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadCurrent();
  }

  ({String cid, String name}) get _current => _stack.last;

  Future<void> _loadCurrent() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final list = await widget.gateway.listFolders(_current.cid);
      if (!mounted) return;
      setState(() {
        _folders = list;
        _loading = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _error = '读取 115 目录失败：$error';
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final pathLabel = _stack.map((e) => e.name).join(' / ');
    return AlertDialog(
      title: const Text('选择 115 同步目录'),
      content: SizedBox(
        width: 420,
        height: 360,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                if (_stack.length > 1)
                  IconButton(
                    onPressed: _loading
                        ? null
                        : () {
                            _stack.removeLast();
                            _loadCurrent();
                          },
                    tooltip: '返回上一级',
                    icon: const Icon(Icons.arrow_back, size: 20),
                  ),
                Expanded(
                  child: Text(
                    pathLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ),
              ],
            ),
            const Divider(),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _error != null
                  ? Center(child: Text(_error!))
                  : _folders.isEmpty
                  ? const Center(child: Text('此目录下没有子文件夹'))
                  : ListView.builder(
                      itemCount: _folders.length,
                      itemBuilder: (context, index) {
                        final folder = _folders[index];
                        return ListTile(
                          leading: const Icon(Icons.folder_outlined),
                          title: Text(folder.name),
                          trailing: const Icon(Icons.chevron_right),
                          onTap: () {
                            _stack.add((cid: folder.id, name: folder.name));
                            _loadCurrent();
                          },
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_current),
          child: Text('选择「${_current.name}」'),
        ),
      ],
    );
  }
}
