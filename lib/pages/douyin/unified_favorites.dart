import 'dart:async' show unawaited;
import 'dart:convert';

import 'package:PiliPlus/pages/douyin/models.dart';
import 'package:PiliPlus/pages/douyin/player_bridge.dart';
import 'package:PiliPlus/pages/douyin/playlist.dart';
import 'package:PiliPlus/pages/douyin/queue.dart';
import 'package:PiliPlus/pages/douyin/repo.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:material_ui/material_ui.dart';

/// 一个「统一收藏夹」文件夹：三平台视频长期混存，各自命名。
class UnifiedFolder {
  UnifiedFolder({
    required this.id,
    required this.name,
    required this.createdAt,
    required this.updatedAt,
    List<PlaylistItem>? items,
  }) : items = items ?? <PlaylistItem>[];

  final String id;
  String name;
  int createdAt;
  int updatedAt;
  final List<PlaylistItem> items;

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'name': name,
    'createdAt': createdAt,
    'updatedAt': updatedAt,
    'items': items.map((e) => e.toJson()).toList(),
  };

  static UnifiedFolder? fromJson(Map<String, dynamic> json) {
    final id = '${json['id'] ?? ''}';
    if (id.isEmpty) return null;
    final items = <PlaylistItem>[];
    final raw = json['items'];
    if (raw is List) {
      for (final e in raw) {
        if (e is Map) {
          final it = PlaylistItem.fromJson(e.cast<String, dynamic>());
          if (it != null) items.add(it);
        }
      }
    }
    return UnifiedFolder(
      id: id,
      name: '${json['name'] ?? '收藏夹'}',
      createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
      updatedAt: (json['updatedAt'] as num?)?.toInt() ?? 0,
      items: items,
    );
  }
}

class _UnifiedState {
  _UnifiedState(this.folders, this.delFolders, this.delItems);
  final List<UnifiedFolder> folders;
  final Set<String> delFolders;
  final Set<String> delItems; // 形如 "folderId|itemKey"
}

/// 统一收藏夹本地存储 + WebDAV 同步。多收藏夹，每夹三平台混排；只同步收藏项
/// 元数据（绝不含视频缓存）。删除用 tombstone + updatedAt 防跨机复活。
abstract final class UnifiedFavRepo {
  static const String _key = 'shortVideoUnifiedFavFolders';
  static const String _legacyKey = 'shortVideoUnifiedFav';
  static const String _remoteFile = 'unified_favorites.json';

  static void Function()? onChanged;
  static void _notify() {
    final cb = onChanged;
    if (cb != null) cb();
  }

  static _UnifiedState _loadState() {
    try {
      final raw = GStorage.localCache.get(_key, defaultValue: '');
      if (raw is String && raw.isNotEmpty) {
        final dec = jsonDecode(raw);
        if (dec is Map) {
          final folders = <UnifiedFolder>[];
          final fr = dec['folders'];
          if (fr is List) {
            for (final e in fr) {
              if (e is Map) {
                final f = UnifiedFolder.fromJson(e.cast<String, dynamic>());
                if (f != null) folders.add(f);
              }
            }
          }
          final delF = <String>{
            for (final e in (dec['delFolders'] as List? ?? const []))
              '$e',
          };
          final delI = <String>{
            for (final e in (dec['delItems'] as List? ?? const [])) '$e',
          };
          return _UnifiedState(folders, delF, delI);
        }
      }
    } catch (_) {}
    return _UnifiedState(<UnifiedFolder>[], <String>{}, <String>{});
  }

  static void _saveState(_UnifiedState s) {
    try {
      GStorage.localCache.put(
        _key,
        jsonEncode(<String, dynamic>{
          'folders': s.folders.map((e) => e.toJson()).toList(),
          'delFolders': s.delFolders.toList(),
          'delItems': s.delItems.toList(),
        }),
      );
    } catch (_) {}
  }

  /// 老单清单（key shortVideoUnifiedFav，纯 PlaylistItem 数组）迁移成「默认收藏夹」。
  static void _migrateLegacyIfNeeded() {
    final s = _loadState();
    if (s.folders.isNotEmpty) return;
    try {
      final raw = GStorage.localCache.get(_legacyKey, defaultValue: '');
      if (raw is! String || raw.isEmpty) return;
      final dec = jsonDecode(raw);
      if (dec is! List) return;
      final items = <PlaylistItem>[];
      for (final e in dec) {
        if (e is Map) {
          final it = PlaylistItem.fromJson(e.cast<String, dynamic>());
          if (it != null) items.add(it);
        }
      }
      if (items.isEmpty) return;
      final now = DateTime.now().millisecondsSinceEpoch;
      s.folders.add(
        UnifiedFolder(
          id: 'default',
          name: '默认收藏夹',
          createdAt: now,
          updatedAt: now,
          items: items,
        ),
      );
      _saveState(s);
    } catch (_) {}
  }

  static List<UnifiedFolder> listFolders() {
    _migrateLegacyIfNeeded();
    return _loadState().folders;
  }

  static UnifiedFolder? folderById(String id) {
    for (final f in listFolders()) {
      if (f.id == id) return f;
    }
    return null;
  }

  static int folderCount() => listFolders().length;

  static void _push() {
    unawaited(UnifiedFavSync.push());
  }

  static String createFolder(String name) {
    final s = _loadState();
    final now = DateTime.now().millisecondsSinceEpoch;
    final id = 'f${now}${s.folders.length}';
    s.folders.add(
      UnifiedFolder(
        id: id,
        name: name.trim().isEmpty ? '新收藏夹' : name.trim(),
        createdAt: now,
        updatedAt: now,
      ),
    );
    _saveState(s);
    _notify();
    _push();
    return id;
  }

  static void renameFolder(String id, String name) {
    final s = _loadState();
    for (final f in s.folders) {
      if (f.id == id) {
        final n = name.trim();
        if (n.isNotEmpty) f.name = n;
        f.updatedAt = DateTime.now().millisecondsSinceEpoch;
        break;
      }
    }
    _saveState(s);
    _notify();
    _push();
  }

  static void deleteFolder(String id) {
    final s = _loadState();
    s.folders.removeWhere((f) => f.id == id);
    s.delFolders.add(id);
    _saveState(s);
    _notify();
    _push();
  }

  /// 返回新增条数（同夹内按 key 去重）。
  static int addItems(String folderId, Iterable<PlaylistItem> items) {
    final s = _loadState();
    var folder = s.folders.firstWhere(
      (f) => f.id == folderId,
      orElse: () {
        final now = DateTime.now().millisecondsSinceEpoch;
        final f = UnifiedFolder(
          id: folderId,
          name: '默认收藏夹',
          createdAt: now,
          updatedAt: now,
        );
        s.folders.add(f);
        return f;
      },
    );
    final existing = <String>{for (final it in folder.items) it.key};
    var added = 0;
    for (final it in items) {
      if (existing.add(it.key)) {
        folder.items.add(it);
        added++;
      }
    }
    if (added > 0) {
      folder.updatedAt = DateTime.now().millisecondsSinceEpoch;
      _saveState(s);
      _notify();
      _push();
    }
    return added;
  }

  /// 加进「默认收藏夹」（没有就自动建一个）。给不便选夹的入口用。
  static int addToDefault(Iterable<PlaylistItem> items) {
    final list = listFolders();
    final id = list.isEmpty ? createFolder('默认收藏夹') : list.first.id;
    return addItems(id, items);
  }

  static void removeItem(String folderId, String key) {
    final s = _loadState();
    for (final f in s.folders) {
      if (f.id == folderId) {
        f.items.removeWhere((e) => e.key == key);
        f.updatedAt = DateTime.now().millisecondsSinceEpoch;
        break;
      }
    }
    s.delItems.add('$folderId|$key');
    _saveState(s);
    _notify();
    _push();
  }

  /// 从远端拉取并并集合并到本地（页面打开时调用），返回是否有变化。
  static Future<bool> pullMerge() async {
    final remote = await UnifiedFavSync.pull();
    if (remote == null) return false;
    final s = _loadState();
    var changed = false;
    // 应用远端删除
    for (final id in remote.delFolders) {
      if (s.folders.any((f) => f.id == id)) {
        s.folders.removeWhere((f) => f.id == id);
        changed = true;
      }
      s.delFolders.add(id);
    }
    for (final ek in remote.delItems) {
      final idx = ek.indexOf('|');
      if (idx <= 0) continue;
      final fid = ek.substring(0, idx);
      final ikey = ek.substring(idx + 1);
      s.delItems.add(ek);
      for (final f in s.folders) {
        if (f.id == fid && f.items.any((e) => e.key == ikey)) {
          f.items.removeWhere((e) => e.key == ikey);
          changed = true;
        }
      }
    }
    // 应用远端文件夹
    for (final rfold in remote.folders) {
      if (s.delFolders.contains(rfold.id)) continue;
      UnifiedFolder? local;
      for (final f in s.folders) {
        if (f.id == rfold.id) {
          local = f;
          break;
        }
      }
      if (local == null) {
        s.folders.add(rfold);
        changed = true;
      } else {
        if (rfold.updatedAt > local.updatedAt) {
          local.name = rfold.name;
          local.updatedAt = rfold.updatedAt;
          changed = true;
        }
        final have = <String>{for (final it in local.items) it.key};
        for (final it in rfold.items) {
          final ek = '${local.id}|${it.key}';
          if (s.delItems.contains(ek)) continue;
          if (have.add(it.key)) {
            local.items.add(it);
            changed = true;
          }
        }
      }
    }
    if (changed) {
      _saveState(s);
      _notify();
    }
    return changed;
  }
}

/// 统一收藏夹的 WebDAV 同步（复用 ShortVideoSync 的同一 WebDAV client）。
abstract final class UnifiedFavSync {
  static const String _remoteFile = 'unified_favorites.json';

  static Future<void> push() async {
    try {
      final s = UnifiedFavRepo._loadState();
      await ShortVideoSync.writeNamed(_remoteFile, s.toJson());
    } catch (_) {}
  }

  static Future<_UnifiedState?> pull() async {
    try {
      final map = await ShortVideoSync.readNamed(_remoteFile);
      if (map == null) return null;
      final folders = <UnifiedFolder>[];
      final fr = map['folders'];
      if (fr is List) {
        for (final e in fr) {
          if (e is Map) {
            final f = UnifiedFolder.fromJson(e.cast<String, dynamic>());
            if (f != null) folders.add(f);
          }
        }
      }
      final delF = <String>{
        for (final e in (map['delFolders'] as List? ?? const [])) '$e',
      };
      final delI = <String>{
        for (final e in (map['delItems'] as List? ?? const [])) '$e',
      };
      return _UnifiedState(folders, delF, delI);
    } catch (_) {
      return null;
    }
  }
}

extension _UnifiedStateJson on _UnifiedState {
  Map<String, dynamic> toJson() => <String, dynamic>{
    'folders': folders.map((e) => e.toJson()).toList(),
    'delFolders': delFolders.toList(),
    'delItems': delItems.toList(),
  };
}

/// 统一收藏页：先列收藏夹，点进去看三平台混排。
class UnifiedFavoritesPage extends StatefulWidget {
  const UnifiedFavoritesPage({super.key});
  @override
  State<UnifiedFavoritesPage> createState() => _UnifiedFavoritesPageState();
}

class _UnifiedFavoritesPageState extends State<UnifiedFavoritesPage> {
  List<UnifiedFolder> _folders = [];

  @override
  void initState() {
    super.initState();
    _reload();
    unawaited(_pull());
  }

  void _reload() {
    if (!mounted) return;
    setState(() => _folders = UnifiedFavRepo.listFolders());
  }

  Future<void> _pull() async {
    final changed = await UnifiedFavRepo.pullMerge();
    if (changed && mounted) _reload();
  }

  Future<void> _create() async {
    final name = await _askName('新建收藏夹', '');
    if (name == null) return;
    UnifiedFavRepo.createFolder(name);
    _reload();
  }

  Future<void> _rename(UnifiedFolder f) async {
    final name = await _askName('重命名收藏夹', f.name);
    if (name == null) return;
    UnifiedFavRepo.renameFolder(f.id, name);
    _reload();
  }

  Future<void> _delete(UnifiedFolder f) async {
    UnifiedFavRepo.deleteFolder(f.id);
    _reload();
  }

  Future<String?> _askName(String title, String init) async {
    final ctrl = TextEditingController(text: init);
    final res = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '收藏夹名称'),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: const Text('取消')),
          FilledButton(
            onPressed: () => Navigator.pop(c, ctrl.text),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    return res;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('统一收藏'),
        actions: [
          IconButton(
            tooltip: '与 WebDAV 同步',
            onPressed: () => unawaited(_pull()),
            icon: const Icon(Icons.sync),
          ),
          IconButton(
            tooltip: '新建收藏夹',
            onPressed: _create,
            icon: const Icon(Icons.create_new_folder_outlined),
          ),
        ],
      ),
      body: _folders.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.collections_bookmark_outlined, size: 44,
                        color: theme.colorScheme.onSurfaceVariant),
                    const SizedBox(height: 12),
                    Text('还没有收藏夹', style: theme.textTheme.titleSmall),
                    const SizedBox(height: 8),
                    Text(
                      '点右上「新建收藏夹」建一个；在抖音/TikTok/B站收藏里多选后点「加入统一收藏」就能存进来。',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              ),
            )
          : ListView.separated(
              itemCount: _folders.length,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (c, i) {
                final f = _folders[i];
                return ListTile(
                  leading: const Icon(Icons.folder_outlined),
                  title: Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
                  subtitle: Text('${f.items.length} 个视频'),
                  trailing: PopupMenuButton<String>(
                    onSelected: (v) {
                      if (v == 'rename') _rename(f);
                      if (v == 'delete') _delete(f);
                    },
                    itemBuilder: (_) => const [
                      PopupMenuItem(value: 'rename', child: Text('重命名')),
                      PopupMenuItem(value: 'delete', child: Text('删除收藏夹')),
                    ],
                  ),
                  onTap: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => UnifiedFolderPage(folderId: f.id),
                      ),
                    );
                    _reload();
                  },
                );
              },
            ),
    );
  }
}

/// 某个收藏夹详情页：三平台混排、可播、可移出。
class UnifiedFolderPage extends StatefulWidget {
  const UnifiedFolderPage({super.key, required this.folderId});
  final String folderId;
  @override
  State<UnifiedFolderPage> createState() => _UnifiedFolderPageState();
}

class _UnifiedFolderPageState extends State<UnifiedFolderPage> {
  List<PlaylistItem> _items = [];
  String _name = '收藏夹';

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    if (!mounted) return;
    final f = UnifiedFavRepo.folderById(widget.folderId);
    setState(() {
      _items = List<PlaylistItem>.of(f?.items ?? const []);
      _name = f?.name ?? '收藏夹';
    });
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
    unawaited(
      openShortVideoQueue(entries, start.clamp(0, entries.length - 1),
          replaceCurrent: true),
    );
  }

  void _remove(PlaylistItem item) {
    UnifiedFavRepo.removeItem(widget.folderId, item.key);
    _reload();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(title: Text('$_name（${_items.length}）')),
      body: _items.isEmpty
          ? Center(child: Text('这个收藏夹还是空的', style: theme.textTheme.bodyMedium))
          : ListView.builder(
              itemCount: _items.length,
              itemBuilder: (c, i) {
                final item = _items[i];
                return ListTile(
                  onTap: () => _play(i),
                  leading: ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: SizedBox(
                      width: 48,
                      height: 64,
                      child: item.cover.isEmpty
                          ? Container(color: theme.dividerColor.withValues(alpha: 0.1))
                          : Image.network(
                              item.cover,
                              fit: BoxFit.cover,
                              cacheWidth: 180,
                              errorBuilder: (_, _, _) => Container(
                                color: theme.dividerColor.withValues(alpha: 0.1),
                              ),
                            ),
                    ),
                  ),
                  title: Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                  subtitle: Text(
                    '${item.platformLabel} · ${item.durationText}'
                    '${item.author.isEmpty ? '' : ' · ${item.author}'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: IconButton(
                    tooltip: '移出',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _remove(item),
                    icon: const Icon(Icons.remove_circle_outline, size: 18),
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
}

/// 弹出「加入哪个收藏夹」选择（列出已有夹 + 新建入口），返回选中的 folderId；
/// 取消返回 null。加入统一收藏的所有入口都走这个，保证能加进指定夹、不再只进默认夹。
Future<String?> pickUnifiedFolder(BuildContext context) async {
  final folders = UnifiedFavRepo.listFolders();
  final picked = await showModalBottomSheet<String>(
    context: context,
    builder: (ctx) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Text('加入哪个收藏夹？',
                style: TextStyle(fontWeight: FontWeight.w600)),
          ),
          Flexible(
            child: ListView(
              shrinkWrap: true,
              children: [
                for (final f in folders)
                  ListTile(
                    leading: const Icon(Icons.folder_outlined),
                    title: Text(f.name,
                        maxLines: 1, overflow: TextOverflow.ellipsis),
                    subtitle: Text('${f.items.length} 个视频'),
                    onTap: () => Navigator.of(ctx).pop(f.id),
                  ),
              ],
            ),
          ),
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.create_new_folder_outlined),
            title: const Text('新建收藏夹…'),
            onTap: () => Navigator.of(ctx).pop('__new__'),
          ),
        ],
      ),
    ),
  );
  if (picked == null) return null;
  if (picked == '__new__') {
    final ctrl = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('新建收藏夹'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(hintText: '收藏夹名称'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(c).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(c).pop(ctrl.text),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (name == null) return null;
    return UnifiedFavRepo.createFolder(name);
  }
  return picked;
}
