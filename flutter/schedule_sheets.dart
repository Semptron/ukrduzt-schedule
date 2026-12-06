part of 'schedule_screen.dart';

class _GroupPickerSheet extends StatefulWidget {
  final List<String> groups;
  final String? currentGroup;
  final bool mandatory;
  final Future<List<String>> Function() onRefresh;

  const _GroupPickerSheet({
    required this.groups,
    required this.onRefresh,
    this.currentGroup,
    this.mandatory = false,
  });

  @override
  State<_GroupPickerSheet> createState() => _GroupPickerSheetState();
}

class _GroupPickerSheetState extends State<_GroupPickerSheet> {
  String _query = '';
  bool _refreshing = false;
  late List<String> _groups = widget.groups;

  @override
  Widget build(BuildContext context) {
    final visible = filterGroups(_groups, _query);
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.of(context).viewInsets.bottom,
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.of(context).size.height * 0.75,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
                child: Text(
                  widget.mandatory ? 'Оберіть свою групу' : 'Вибір групи',
                  style: Theme.of(context).textTheme.titleMedium,
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: TextField(
                  autofocus: true,
                  decoration: const InputDecoration(
                    prefixIcon: Icon(Icons.search),
                    hintText: 'Пошук: 101, ЛЛГ, ет-з26…',
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  onChanged: (v) => setState(() => _query = v),
                ),
              ),
              if (visible.isEmpty)
                Padding(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    children: [
                      const Icon(Icons.search_off, size: 40, color: Colors.grey),
                      const SizedBox(height: 8),
                      Text(
                        _groups.isEmpty
                            ? 'Список груп ще не завантажено — перевірте інтернет'
                            : 'Нічого не знайдено за «$_query»',
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        onPressed: _refreshing ? null : _refresh,
                        icon: _refreshing
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(strokeWidth: 2),
                              )
                            : const Icon(Icons.refresh, size: 18),
                        label: const Text('Оновити список'),
                      ),
                    ],
                  ),
                )
              else
                Flexible(
                  child: ListView.builder(
                    shrinkWrap: true,
                    itemCount: visible.length,
                    itemBuilder: (context, i) {
                      final g = visible[i];
                      final selected = g == widget.currentGroup;
                      return ListTile(
                        dense: true,
                        visualDensity: VisualDensity.compact,
                        leading: Icon(
                          selected ? Icons.check_circle : Icons.circle_outlined,
                          size: 20,
                          color: selected
                              ? Theme.of(context).colorScheme.primary
                              : null,
                        ),
                        title: Text(g),
                        onTap: () => Navigator.pop(context, g),
                      );
                    },
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _refresh() async {
    setState(() => _refreshing = true);
    try {
      final fresh = await widget.onRefresh();
      if (mounted) setState(() => _groups = fresh);
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }
}

class _BellsSheet extends StatelessWidget {
  final List<BellSlot> bells;
  final DateTime nowKyiv;

  const _BellsSheet({required this.bells, required this.nowKyiv});

  @override
  Widget build(BuildContext context) {
    final currentIdx = currentBellIndex(bells, nowKyiv);
    final nextIdx = nextBellIndex(bells, nowKyiv);
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.of(context).size.height * 0.7,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text(
                'Розклад дзвінків',
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
                children: [
                  for (var i = 0; i < bells.length; i++)
                    ListTile(
                      dense: true,
                      visualDensity: VisualDensity.compact,
                      leading: Text(
                        '${bells[i].number}',
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 14,
                        ),
                      ),
                      title: Text('${bells[i].start} – ${bells[i].end}'),
                      tileColor: i == currentIdx
                          ? Theme.of(context).colorScheme.primaryContainer
                          : null,
                      trailing: i == currentIdx
                          ? const Text(
                              'зараз',
                              style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.bold,
                              ),
                            )
                          : (i == nextIdx
                              ? Text(
                                  'наступна',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: Theme.of(context)
                                        .colorScheme
                                        .onSurfaceVariant,
                                  ),
                                )
                              : null),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
