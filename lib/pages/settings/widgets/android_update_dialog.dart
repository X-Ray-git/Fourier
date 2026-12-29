import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../common/widgets/feedback_toast.dart';
import '../../../services/app_update_service.dart';
import '../../../services/app_version_service.dart';

class AndroidUpdateDialog extends StatefulWidget {
  const AndroidUpdateDialog({
    super.key,
    required this.release,
    this.downloadAndInstall = AppUpdateService.downloadAndInstallAndroid,
  });

  final Future<bool> Function(
    AppUpdateRelease release, {
    required void Function(int, int) onProgress,
    CancelToken? cancelToken,
  })
  downloadAndInstall;

  final AppUpdateRelease release;

  @override
  State<AndroidUpdateDialog> createState() => _AndroidUpdateDialogState();
}

class _AndroidUpdateDialogState extends State<AndroidUpdateDialog> {
  CancelToken? _cancelToken;
  bool _downloading = false;
  int _received = 0;
  int _total = 0;

  double? get _progress => _total > 0 ? _received / _total : null;

  Future<void> _install() async {
    if (_downloading) return;
    final cancelToken = CancelToken();
    setState(() {
      _cancelToken = cancelToken;
      _downloading = true;
      _received = 0;
      _total = widget.release.asset.size;
    });
    try {
      final installerOpened = await widget.downloadAndInstall(
        widget.release,
        cancelToken: cancelToken,
        onProgress: (received, total) {
          if (!mounted) return;
          setState(() {
            _received = received;
            _total = total > 0 ? total : widget.release.asset.size;
          });
        },
      );
      if (!mounted) return;
      if (!installerOpened) {
        AppFeedback.info('需要安装权限', '授权后返回 Fourier，再次点击“下载并安装”');
      }
    } on DioException catch (error) {
      if (!mounted) return;
      if (!CancelToken.isCancel(error)) {
        AppFeedback.error('下载失败', '无法下载安装包，请稍后重试');
      }
    } on FormatException catch (error) {
      if (!mounted) return;
      AppFeedback.error('安装包不可用', error.message);
    } on PlatformException catch (error) {
      if (!mounted) return;
      AppFeedback.error('无法开始安装', error.message ?? '系统安装器不可用');
    } finally {
      if (mounted) {
        setState(() {
          _downloading = false;
          _cancelToken = null;
        });
      }
    }
  }

  @override
  void dispose() {
    _cancelToken?.cancel('dialog_disposed');
    super.dispose();
  }

  void _cancelOrClose() {
    _cancelToken?.cancel('user_cancelled');
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final release = widget.release;
    final notes = release.notes.trim().isEmpty
        ? '本次发布没有附加说明。'
        : release.notes.trim();
    final megabytes = release.asset.size / (1024 * 1024);

    return PopScope(
      canPop: !_downloading,
      child: AlertDialog(
        title: Text('发现新版本 v${release.version}'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460, maxHeight: 420),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '当前版本 v${AppVersionService.version} · 安装包 ${megabytes.toStringAsFixed(1)} MB',
                style: TextStyle(
                  fontSize: 12,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              Flexible(
                child: SingleChildScrollView(
                  child: SelectableText(
                    notes,
                    style: const TextStyle(height: 1.5),
                  ),
                ),
              ),
              if (_downloading) ...[
                const SizedBox(height: 18),
                LinearProgressIndicator(value: _progress),
                const SizedBox(height: 6),
                Text(
                  _progress == null
                      ? '正在下载…'
                      : '正在下载 ${(_progress! * 100).round()}%',
                  style: TextStyle(
                    fontSize: 12,
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: _cancelOrClose,
            child: Text(_downloading ? '取消下载' : '稍后'),
          ),
          FilledButton.icon(
            onPressed: _downloading ? null : _install,
            icon: const Icon(Icons.download_rounded),
            label: const Text('下载并安装'),
          ),
        ],
      ),
    );
  }
}
