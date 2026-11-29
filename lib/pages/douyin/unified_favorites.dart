import 'dart:async' show unawaited;
import 'dart:convert';

import 'package:PiliPlus/pages/douyin/models.dart';
import 'package:PiliPlus/pages/douyin/player_bridge.dart';
import 'package:PiliPlus/pages/douyin/playlist.dart';
import 'package:PiliPlus/pages/douyin/queue.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// 统一收藏夹的本地存储：把抖音 / TikTok / B 站三个平台选中的视频长期混存
/// 在同一个收藏文件夹里（与「播放列表」分开，是长期收藏，不是临时播放队列）。
/// 直接复用 [PlaylistItem]（已含三平台、toJson/fromJson/toEntry），只换一个
/// 独立的 GStorage key，互不覆盖。
abstract final class UnifiedFavRepo {
  static const String _key = 'shortVideoUnifiedFav';

  static void Function()? onChanged;

  static void _notifyChanged() {
    final callback = onChanged;
    if (callback != null) callback();
  }

  static List<PlaylistItem> load() {
    try {
      final Object? raw = GStorage.localCache.get(_key, defaultValue: '');
      if (raw is! String || raw.isEmpty) return [];
      final Object? decoded = jsonDecode(raw);
      if (decoded is! List) return [];
      final items = <PlaylistItem>[];
      for (final entry in decoded) {
        if (entry is! Map) continue;
        final item = PlaylistItem.fromJson(entry.cast<String, dynamic>());
        if (item != null) items.add(item);
      }
      return items;
    } catch (_) {
      return [];
    }
  }

  static void save(List<PlaylistItem> items) {
    try {
      GStorage.localCache.put(
        _key,
        jsonEncode(items.map((e) => e.toJson()).toList()),
      );
    } catch (_) {}
  }

  /// 追加去重（同一条已在里面就跳过；只补齐 cid 的也计 1）。返回新增条数。
  static int add(Iterable<PlaylistItem> items) {
    final current = load();
    final indexByKey = <String, int>{
      for (var i = 0; i < current.length; i++) current[i].key: i,
    };
    var added = 0;
    var upgraded = 0;
    for (final item in items) {
      final at = indexByKey[item.key];
      if (at != null) {
        final existing = current[at];
        if (existing.isBili && existing.cid == null && item.cid != null) {
          current[at] = PlaylistItem(
            type: existing.type,
            title: existing.title,
            author: existing.author,
            cover: existing.cover,
            durationMs: existing.durationMs,
            bvid: existing.bvid,
            cid: item.cid,
          );
          upgraded++;
        }
        continue;
      }
      indexByKey[item.key] = current.length;
      current.add(item);
      added++;
    }
    if (added > 0 || upgraded > 0) {
      save(current);
      _notifyChanged();
    }
    return added + upgraded;
  }

  static void remove(String key) {
    final current = load()..removeWhere((e) => e.key == key);
    save(current);
    _notifyChanged();
  }

  static bool contains(String key) => load().any((e) => e.key == key);

  static void clear() {
    save([]);
    _notifyChanged();
  }

  static int get length => load().length;
}

/// 统一收藏页：三平台混排、可播、可删、可清空。
class UnifiedFavoritesPage extends StatefulWidget {
  const UnifiedFavoritesPage({super.key, this.currentKey, this.onPlay});

  final String? currentKey;
  final void Function(List<QueueEntry> entries, int index)? onPlay;

  @override
  State<UnifiedFavoritesPage> createState() => _UnifiedFavoritesPageState();
}

class _UnifiedFavoritesPageState extends State<UnifiedFavoritesPage> {
  List<PlaylistItem> _items = [];

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    if (!mounted) return;
    setState(() => _items = UnifiedFavRepo.load());
  }

  void _play(int index) {
    final entries = <QueueEntry>[];
    var start = 0;
    for (var i = 0; i < _items.length; i++) {
      final entry = _items[i].toEntry();
      if (entry == null) continue;
      if (i < index) start++;
      entries.add(entry);
    }
    if (entries.isEmpty) {
      SmartDialog.showToast('收藏里没有可播放的条目');
      return;
    }
    final at = start.clamp(0, entries.length - 1);
    final onPlay = widget.onPlay;
    if (onPlay != null) {
      onPlay(entries, at);
      Navigator.of(context).maybePop();
      return;
    }
    unawaited(openShortVideoQueue(entries, at, replaceCurrent: true));
  }

  void _remove(PlaylistItem item) {
    UnifiedFavRepo.remove(item.key);
    _reload();
  }

  void _move(int from, int to) {
    if (from < 0 || from >= _items.length) return;
    if (to < 0 || to >= _items.length) return;
    final next = List<PlaylistItem>.of(_items);
    final item = next.removeAt(from);
    next.insert(to, item);
    UnifiedFavRepo.save(next);
    UnifiedFavRepo.onChanged?.call();
    setState(() => _items = next);
  }

  Future<void> _clear() async {
    if (_items.isEmpty) return;
    UnifiedFavRepo.clear();
    _reload();
    SmartDialog.showToast('已清空统一收藏');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: Text('统一收藏 ${_items.length}'),
        actions: [
          IconButton(
            tooltip: '清空',
            onPressed: _items.isEmpty ? null : _clear,
            icon: const Icon(Icons.delete_outline),
          ),
        ],
      ),
      body: _items.isEmpty
          ? _empty(theme)
          : ReorderableListView.builder(
              buildDefaultDragHandles: false,
              itemCount: _items.length,
              onReorderItem: _move,
              itemBuilder: (context, index) {
                final item = _items[index];
                final isCurrent = item.key == widget.currentKey;
                return ListTile(
                  key: ValueKey(item.key),
                  onTap: () => _play(index),
                  selected: isCurrent,
                  selectedTileColor: theme.colorScheme.primary.withValues(
                    alpha: 0.12,
                  ),
                  leading: ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: SizedBox(
                      width: 48,
                      height: 64,
                      child: item.cover.isEmpty
                          ? Container(
                              color: theme.dividerColor.withValues(alpha: 0.1),
                            )
                          : Image.network(
                              item.cover,
                              fit: BoxFit.cover,
                              cacheWidth: 180,
                              errorBuilder: (_, _, _) => Container(
                                color: theme.dividerColor.withValues(
                                  alpha: 0.1,
                                ),
                              ),
                            ),
                    ),
                  ),
                  title: Text(
                    item.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${item.platformLabel} · ${item.durationText}'
                    '${item.author.isEmpty ? '' : ' · ${item.author}'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      ReorderableDragStartListener(
                        index: index,
                        child: const Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 8,
                          ),
                          child: Icon(Icons.drag_handle, size: 20),
                        ),
                      ),
                      IconButton(
                        tooltip: '移出统一收藏',
                        visualDensity: VisualDensity.compact,
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(
                          minWidth: 34,
                          minHeight: 34,
                        ),
                        onPressed: () => _remove(item),
                        icon: const Icon(Icons.remove_circle_outline, size: 18),
                      ),
                    ],
                  ),
                );
              },
            ),
      bottomNavigationBar: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          child: FilledButton.icon(
            onPressed: _items.isEmpty ? null : () => _play(0),
            icon: const Icon(Icons.play_arrow),
            label: Text('播放全部 ${_items.length} 条'),
          ),
        ),
      ),
    );
  }

  Widget _empty(ThemeData theme) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.bookmark_border,
              size: 44,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(height: 12),
            Text('统一收藏还是空的', style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            Text(
              '在抖音收藏、TikTok 收藏、B 站收藏里多选后点「加入统一收藏」，'
              '三个平台的视频会长期存在这里，混排连着播。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
