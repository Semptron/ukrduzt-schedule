import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:http/http.dart' as http;
import 'package:http_parser/http_parser.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'api_config.dart' show kApiBaseUrl, kHttpHeaders, kMetadataTimeout, kScheduleTimeout;
import 'error_reporter.dart';

/// SharedPreferences key for the optional X-Sync-Token the user enters to
/// authenticate manual uploads against a production backend that has
/// SYNC_TOKEN set. Stored locally so the user doesn't retype it each time.
const String kSyncTokenPrefsKey = 'ukrduzt_sync_token_v1';

/// SharedPreferences key for the currently selected group. Mirrors
/// `kSelectedGroupPrefsKey` in schedule_screen.dart — duplicated here so this
/// screen can read the student's group without importing the (large) schedule
/// screen file. **If you change one, change the other.**
const String kSelectedGroupPrefsKey = 'ukrduzt_selected_group_v1';

/// Prefix of the per-group schedule cache key that schedule_screen reads on
/// startup and on fetch-failure: `_scheduleCacheKey(group)` returns
/// `'ukrduzt_schedule_cache_$group'`. Mirrors schedule_screen.dart. Writing
/// into `'$kScheduleCacheKeyPrefix$group'` is how "load PDF for myself" feeds
/// the schedule screen with the student's own copy. **Keep in sync.**
const String kScheduleCacheKeyPrefix = 'ukrduzt_schedule_cache_';

/// One entry in the list of manually-uploaded schedule files.
class ManualUploadEntry {
  final int id;
  final String originalName;
  final String sha256;
  final int lessonCount;
  final int warningsCount;
  final String uploadedAt;
  final String? note;

  ManualUploadEntry({
    required this.id,
    required this.originalName,
    required this.sha256,
    required this.lessonCount,
    required this.warningsCount,
    required this.uploadedAt,
    this.note,
  });

  factory ManualUploadEntry.fromJson(Map<String, dynamic> json) {
    return ManualUploadEntry(
      id: json['id'] as int,
      originalName: (json['original_name'] as String?) ?? '',
      sha256: (json['sha256'] as String?) ?? '',
      lessonCount: (json['lesson_count'] as int?) ?? 0,
      warningsCount: (json['warnings_count'] as int?) ?? 0,
      uploadedAt: (json['uploaded_at'] as String?) ?? '',
      note: json['note'] as String?,
    );
  }
}

/// Result of an upload attempt — either the server's success payload or a
/// human-readable error message. Kept as a plain class (not Either) so the
/// widget tree can switch on `.ok` without a dependency.
class UploadResult {
  final bool ok;
  final String? message;
  final int? lessonsAdded;
  final int? warningsCount;
  final int? manualId;

  UploadResult.ok({
    required this.lessonsAdded,
    required this.warningsCount,
    required this.manualId,
  })  : ok = true,
        message = null;

  UploadResult.error(this.message)
      : ok = false,
        lessonsAdded = null,
        warningsCount = null,
        manualId = null;
}

/// Stateful screen that lets a trusted user (curator) push a PDF schedule
/// onto the backend so its rows override the portal's for the same
/// (date, group, lesson_number). The backend gates this behind X-Sync-Token
/// when SYNC_TOKEN is configured; we store that token locally.
class ManualUploadScreen extends StatefulWidget {
  final String apiBaseUrl;

  const ManualUploadScreen({super.key, this.apiBaseUrl = kApiBaseUrl});

  @override
  State<ManualUploadScreen> createState() => _ManualUploadScreenState();
}

class _ManualUploadScreenState extends State<ManualUploadScreen> {
  final TextEditingController _tokenController = TextEditingController();
  final TextEditingController _noteController = TextEditingController();
  String? _selectedFileName;
  int? _selectedFileSize;
  String? _selectedFilePath;
  bool _uploading = false;
  bool _loadingList = true;
  String? _statusMessage;
  bool _statusOk = false;
  List<ManualUploadEntry> _uploads = [];

  // "Для себе" (default) = parse the PDF via the public /api/v1/parse-pdf
  // endpoint and cache the result locally on THIS phone — no token, no server
  // write, each student loads their own copy. "Для всіх" = the original
  // curator flow that persists to the server via /admin/upload (token-gated).
  bool _loadForSelf = true;
  String? _selectedGroup;

  @override
  void initState() {
    super.initState();
    _loadTokenAndRefresh();
  }

  @override
  void dispose() {
    _tokenController.dispose();
    _noteController.dispose();
    super.dispose();
  }

  Future<void> _loadTokenAndRefresh() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(kSyncTokenPrefsKey);
      if (saved != null && saved.isNotEmpty && mounted) {
        _tokenController.text = saved;
      }
      final group = prefs.getString(kSelectedGroupPrefsKey);
      _selectedGroup = (group != null && group.isNotEmpty) ? group : null;
      await _refreshList();
    } catch (e, st) {
      debugPrint('_loadTokenAndRefresh failed: $e');
      await reportException(
        e,
        stackTrace: st,
        hints: {'where': 'loadManualUploadState'},
      );
      if (!mounted) return;
      setState(() {
        _loadingList = false;
        _statusOk = false;
        _statusMessage = 'Не вдалося завантажити локальні дані.';
      });
    }
  }

  Map<String, String> get _authHeaders {
    final token = _tokenController.text.trim();
    final h = Map<String, String>.from(kHttpHeaders);
    if (token.isNotEmpty) h['X-Sync-Token'] = token;
    return h;
  }

  Future<void> _pickFile() async {
    setState(() => _statusMessage = null);
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['pdf'],
        withData: false,
      );
      if (result == null || result.files.isEmpty) return;
      final f = result.files.single;
      if (!mounted) return;
      setState(() {
        _selectedFileName = f.name;
        _selectedFileSize = f.size;
        _selectedFilePath = f.path;
        _statusMessage = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusMessage = 'Не вдалося вибрати файл: $e';
        _statusOk = false;
      });
    }
  }

  /// "Для себе" path: parse the PDF through the public /api/v1/parse-pdf
  /// endpoint (no token, no server-side persistence) and write the resulting
  /// lessons into the per-group schedule cache that schedule_screen already
  /// reads on startup and on fetch-failure. Each student thus loads the
  /// curator's Telegram PDF onto their own phone only.
  Future<void> _uploadForSelf() async {
    if (_selectedFilePath == null || _selectedFileName == null) {
      setState(() {
        _statusMessage = 'Спочатку виберіть PDF-файл';
        _statusOk = false;
      });
      return;
    }
    final group = _selectedGroup;
    if (group == null || group.isEmpty) {
      setState(() {
        _statusMessage = 'Спершу оберіть свою групу на екрані «Розклад» — '
            'щоб знати, під якою групою зберегти пари з файлу.';
        _statusOk = false;
      });
      return;
    }
    setState(() {
      _uploading = true;
      _statusMessage = null;
    });
    try {
      final uri = Uri.parse('${widget.apiBaseUrl}/api/v1/parse-pdf')
          .replace(queryParameters: {'group': group});
      final request = http.MultipartRequest('POST', uri)
        ..headers.addAll(kHttpHeaders)
        ..files.add(
          await http.MultipartFile.fromPath(
            'file',
            _selectedFilePath!,
            filename: _selectedFileName,
            contentType: MediaType('application', 'pdf'),
          ),
        );

      final streamed = await request.send().timeout(kScheduleTimeout);
      final resp = await http.Response.fromStream(streamed);
      final body = jsonDecode(resp.body) as Map<String, dynamic>;

      if (resp.statusCode == 200) {
        final items = body['items'] as List<dynamic>? ?? [];
        if (items.isEmpty) {
          final groups =
              (body['groups'] as List<dynamic>? ?? []).join(', ');
          if (!mounted) return;
          setState(() {
            _statusOk = false;
            _statusMessage = groups.isEmpty
                ? 'У файлі не знайдено пар для групи «$group». '
                    'Перевірте, що це ваш розклад.'
                : 'Групу «$group» не знайдено у файлі. '
                    'У файлі групи: $groups';
            _uploading = false;
          });
          return;
        }
        // Cache locally under the exact key schedule_screen reads.
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          '$kScheduleCacheKeyPrefix$group',
          jsonEncode(items),
        );
        final staleness = body['staleness_warning'] as String?;
        if (!mounted) return;
        setState(() {
          _statusOk = true;
          _statusMessage = 'Завантажено ${items.length} пар для групи '
              '«$group» на цей телефон. Відкрийте «Розклад» — пари вже там '
              'й доступні офлайн.'
              '${staleness != null ? '\n\n⚠ $staleness' : ''}';
          _selectedFileName = null;
          _selectedFileSize = null;
          _selectedFilePath = null;
          _uploading = false;
        });
      } else {
        if (!mounted) return;
        final detail = body['detail'] ?? 'Помилка ${resp.statusCode}';
        setState(() {
          _statusOk = false;
          _statusMessage = detail.toString();
          _uploading = false;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusOk = false;
        _statusMessage = 'Помилка завантаження: $e';
        _uploading = false;
      });
    }
  }

  Future<void> _upload() async {
    if (_loadForSelf) {
      await _uploadForSelf();
      return;
    }
    if (_selectedFilePath == null || _selectedFileName == null) {
      setState(() {
        _statusMessage = 'Спочатку виберіть PDF-файл';
        _statusOk = false;
      });
      return;
    }
    setState(() {
      _uploading = true;
      _statusMessage = null;
    });

    final prefs = await SharedPreferences.getInstance();
    final token = _tokenController.text.trim();
    if (token.isNotEmpty) {
      await prefs.setString(kSyncTokenPrefsKey, token);
    }

    try {
      final uri = Uri.parse('${widget.apiBaseUrl}/api/v1/admin/upload');
      final request = http.MultipartRequest('POST', uri)
        ..headers.addAll(_authHeaders)
        ..fields['note'] = _noteController.text.trim()
        ..files.add(
          await http.MultipartFile.fromPath(
            'file',
            _selectedFilePath!,
            filename: _selectedFileName,
            contentType: MediaType('application', 'pdf'),
          ),
        );

      final streamed = await request.send().timeout(kScheduleTimeout);
      final resp = await http.Response.fromStream(streamed);
      final body = jsonDecode(resp.body) as Map<String, dynamic>;

      if (resp.statusCode == 201) {
        if (!mounted) return;
        setState(() {
          _statusOk = true;
          _statusMessage =
              'Завантажено: ${body['lessons_added']} пар${body['warnings_count'] != null && (body['warnings_count'] as int) > 0 ? ", попереджень: ${body['warnings_count']}" : ""}.';
          _selectedFileName = null;
          _selectedFileSize = null;
          _selectedFilePath = null;
          _noteController.clear();
          _uploading = false;
        });
        await _refreshList();
      } else {
        if (!mounted) return;
        final detail = body['detail'] ?? 'Помилка ${resp.statusCode}';
        setState(() {
          _statusOk = false;
          _statusMessage = detail.toString();
          _uploading = false;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusOk = false;
        _statusMessage = 'Помилка завантаження: $e';
        _uploading = false;
      });
    }
  }

  Future<void> _refreshList() async {
    setState(() => _loadingList = true);
    try {
      final uri = Uri.parse('${widget.apiBaseUrl}/api/v1/admin/uploads');
      final resp = await http.get(uri, headers: _authHeaders)
          .timeout(kMetadataTimeout);
      if (!mounted) return;
      if (resp.statusCode == 200) {
        final data = jsonDecode(resp.body) as Map<String, dynamic>;
        final list = (data['uploads'] as List<dynamic>? ?? [])
            .map((e) => ManualUploadEntry.fromJson(e as Map<String, dynamic>))
            .toList();
        setState(() {
          _uploads = list;
          _loadingList = false;
        });
      } else if (resp.statusCode == 403) {
        setState(() {
          _uploads = [];
          _loadingList = false;
          if (_statusMessage == null) {
            _statusMessage = 'Потрібен дійсний X-Sync-Token для перегляду списку';
            _statusOk = false;
          }
        });
      } else {
        setState(() {
          _loadingList = false;
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingList = false;
        _uploads = [];
      });
    }
  }

  Future<void> _deleteEntry(int id) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Видалити файл?'),
        content: const Text(
          'Це видалить усі пари з цього файлу. Для тих самих дат і груп знову '
          'з\'явиться розклад з порталу.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Скасувати'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Видалити'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    try {
      final uri = Uri.parse('${widget.apiBaseUrl}/api/v1/admin/uploads/$id');
      final resp = await http.delete(uri, headers: _authHeaders)
          .timeout(kMetadataTimeout);
      if (!mounted) return;
      if (resp.statusCode == 200) {
        setState(() {
          _statusOk = true;
          _statusMessage = 'Файл видалено';
        });
        await _refreshList();
      } else {
        final body = jsonDecode(resp.body) as Map<String, dynamic>;
        setState(() {
          _statusOk = false;
          _statusMessage = (body['detail'] ?? 'Помилка ${resp.statusCode}').toString();
        });
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _statusOk = false;
        _statusMessage = 'Помилка видалення: $e';
      });
    }
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes Б';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} КБ';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} МБ';
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Додати розклад з файлу'),
        actions: [
          IconButton(
            icon: const Icon(Icons.refresh),
            onPressed: _refreshList,
            tooltip: 'Оновити список',
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(16),
          children: [
            _introCard(),
            const SizedBox(height: 12),
            _buildModeToggle(),
            const SizedBox(height: 16),
            if (_loadForSelf)
              _buildSelfInfoCard()
            else ...[
              _tokenField(),
              const SizedBox(height: 12),
              _filePickerRow(),
              const SizedBox(height: 12),
              _noteField(),
              const SizedBox(height: 16),
              _uploadButton(),
            ],
            if (_loadForSelf) ...[
              _filePickerRow(),
              const SizedBox(height: 16),
              _uploadButton(),
            ],
            if (_statusMessage != null) ...[
              const SizedBox(height: 12),
              _statusBanner(),
            ],
            if (!_loadForSelf) ...[
              const SizedBox(height: 24),
              Text(
                'Завантажені файли',
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              _uploadsList(),
            ],
          ],
        ),
      ),
    );
  }

  Widget _introCard() {
    return Card(
      color: Theme.of(context).colorScheme.primaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.info_outline,
                color: Theme.of(context).colorScheme.onPrimaryContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Куратор скинув PDF-розклад у чат Telegram? Завантажте його тут. '
                '«Для себе» — пари збережуться лише на вашому телефоні (офлайн, '
                'токен не потрібен), кожен студент завантажує собі сам. '
                '«Для всіх» — пари публікуються на сервер і заміняють сайтні '
                'для всіх одногрупників (потрібен X-Sync-Token, якщо сервер '
                'його налаштував).',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onPrimaryContainer,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildModeToggle() {
    return SegmentedButton<bool>(
      segments: const [
        ButtonSegment<bool>(
          value: true,
          label: Text('Для себе'),
          icon: Icon(Icons.phone_android),
        ),
        ButtonSegment<bool>(
          value: false,
          label: Text('Для всіх'),
          icon: Icon(Icons.cloud),
        ),
      ],
      selected: {_loadForSelf},
      onSelectionChanged: (selection) {
        setState(() {
          _loadForSelf = selection.first;
          _statusMessage = null;
        });
      },
    );
  }

  Widget _buildSelfInfoCard() {
    return Card(
      color: Theme.of(context).colorScheme.secondaryContainer,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.phone_android,
                color: Theme.of(context).colorScheme.onSecondaryContainer),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                _selectedGroup == null
                    ? 'Пари збережуться лише на цьому телефоні. Спершу '
                        'оберіть свою групу на екрані «Розклад» — тут я '
                        'відфільтрую її з PDF і покладу в кеш розкладу.'
                    : 'Пари для групи «$_selectedGroup» збережуться лише на '
                        'цьому телефоні (офлайн). Інші студенти їх не '
                        'побачать — кожен завантажує PDF собі сам. Токен '
                        'не потрібен.',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSecondaryContainer,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tokenField() {
    return TextField(
      controller: _tokenController,
      decoration: const InputDecoration(
        labelText: 'X-Sync-Token (необов\'язково)',
        hintText: 'лише якщо на сервері встановлено SYNC_TOKEN',
        border: OutlineInputBorder(),
        prefixIcon: Icon(Icons.vpn_key_outlined),
      ),
      onChanged: (_) => setState(() => _statusMessage = null),
    );
  }

  Widget _noteField() {
    return TextField(
      controller: _noteController,
      decoration: const InputDecoration(
        labelText: 'Помітка (необов\'язково)',
        hintText: 'напр. «розклад від куратора 24.11»',
        border: OutlineInputBorder(),
        prefixIcon: Icon(Icons.note_outlined),
      ),
    );
  }

  Widget _filePickerRow() {
    return Row(
      children: [
        Expanded(
          child: OutlinedButton.icon(
            onPressed: _uploading ? null : _pickFile,
            icon: const Icon(Icons.attach_file),
            label: const Text('Вибрати PDF'),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            _selectedFileName == null
                ? 'Файл не вибрано'
                : '$_selectedFileName'
                    '${_selectedFileSize != null ? '  ·  ${_formatSize(_selectedFileSize!)}' : ''}',
            overflow: TextOverflow.ellipsis,
            style: Theme.of(context).textTheme.bodyMedium,
          ),
        ),
      ],
    );
  }

  Widget _uploadButton() {
    return FilledButton.icon(
      onPressed: _uploading || _selectedFilePath == null ? null : _upload,
      icon: _uploading
          ? const SizedBox(
              width: 18,
              height: 18,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.cloud_upload),
      label: Text(_uploading
          ? 'Завантаження…'
          : (_loadForSelf ? 'Завантажити на телефон' : 'Завантажити на сервер')),
    );
  }

  Widget _statusBanner() {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: _statusOk
            ? Theme.of(context).colorScheme.tertiaryContainer
            : Theme.of(context).colorScheme.errorContainer,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            _statusOk ? Icons.check_circle : Icons.error_outline,
            color: _statusOk
                ? Theme.of(context).colorScheme.onTertiaryContainer
                : Theme.of(context).colorScheme.onErrorContainer,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _statusMessage ?? '',
              style: TextStyle(
                color: _statusOk
                    ? Theme.of(context).colorScheme.onTertiaryContainer
                    : Theme.of(context).colorScheme.onErrorContainer,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _uploadsList() {
    if (_loadingList) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 24),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_uploads.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 24),
        child: Center(
          child: Text(
            'Поки що жодного файлу не завантажено',
            style: Theme.of(context).textTheme.bodyMedium,
          ),
        ),
      );
    }
    return Column(
      children: _uploads.map((e) => _uploadTile(e)).toList(),
    );
  }

  Widget _uploadTile(ManualUploadEntry e) {
    return Card(
      child: ListTile(
        leading: const Icon(Icons.picture_as_pdf),
        title: Text(e.originalName),
        subtitle: Text(
          [
            if (e.note != null && e.note!.isNotEmpty) '“${e.note}”',
            '${e.lessonCount} пар',
            if (e.warningsCount > 0) 'попереджень: ${e.warningsCount}',
            e.uploadedAt,
          ].join('  ·  '),
        ),
        trailing: IconButton(
          icon: const Icon(Icons.delete_outline),
          tooltip: 'Видалити',
          onPressed: () => _deleteEntry(e.id),
        ),
      ),
    );
  }
}
