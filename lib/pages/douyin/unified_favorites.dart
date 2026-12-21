import 'dart:async' show TimeoutException, Timer, unawaited;
import 'dart:convert';

import 'package:PiliPlus/pages/douyin/cache.dart';
import 'package:PiliPlus/pages/douyin/diag_probe.dart';
import 'package:PiliPlus/pages/douyin/models.dart';
import 'package:PiliPlus/pages/douyin/player_bridge.dart';
import 'package:PiliPlus/pages/douyin/playlist.dart';
import 'package:PiliPlus/pages/douyin/queue.dart';
import 'package:PiliPlus/pages/douyin/repo.dart';
import 'package:PiliPlus/pages/douyin/web.dart';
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
    UnifiedFavSync.schedulePush();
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
  static Timer? _pushTimer;

  /// 合并短时间内的多次写：批量移出/加入时每条改动都会触发一次写，
  /// 并发 PUT 同一文件可能让旧快照覆盖新快照，这里只保留最后一次。
  static void schedulePush() {
    _pushTimer?.cancel();
    _pushTimer = Timer(const Duration(milliseconds: 500), () {
      _pushTimer = null;
      unawaited(push());
    });
  }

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
  bool _pulling = false;

  @override
  void initState() {
    super.initState();
    _reload();
    unawaited(_pull(silent: true));
  }

  void _reload() {
    if (!mounted) return;
    setState(() => _folders = UnifiedFavRepo.listFolders());
  }

  /// 「刷新」= 与 WebDAV 同步统一收藏的**元数据**（unified_favorites.json）。
  ///
  /// ⚠️ 它不解析 TikTok 收藏——TikTok 收藏解析的入口在 TikTok 收藏页的
  /// 「打开网页 / 抓取」（web_page.dart / DouyinWebPage）。
  ///
  /// 2026-12-21：以前这里没有任何 loading/结果反馈，WebDAV 慢时看起来像
  /// 「长时间黑屏/无结果」。现在给 6 秒超时 + 进行中 spinner + 结果提示。
  Future<void> _pull({bool silent = false}) async {
    if (_pulling) return;
    if (silent && !ShortVideoSync.configured) return;
    final sw = Stopwatch()..start();
    setState(() => _pulling = true);
    try {
      var changed = false;
      try {
        changed = await UnifiedFavRepo.pullMerge().timeout(
          const Duration(seconds: 6),
        );
      } on TimeoutException {
        if (mounted) {
          setState(() => _pulling = false);
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('WebDAV 同步超时（6 秒）：网络或服务器没响应，稍后再试')),
          );
        }
        return;
      }
      if (changed && mounted) _reload();
      final ms = sw.elapsedMilliseconds;
      DiagProbe.event('unified-pull', <String, Object?>{
        'changed': changed,
        'elapsedMs': ms,
        'folders': _folders.length,
      });
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              changed
                  ? '已与 WebDAV 同步统一收藏（$ms ms）'
                  : '已查 WebDAV：统一收藏没有变化（$ms ms）\nTikTok 收藏解析请到 TikTok 收藏页点「打开网页 / 抓取」',
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('统一收藏同步失败：$e')),
        );
      }
    } finally {
      if (mounted) setState(() => _pulling = false);
    }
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
            tooltip: _pulling ? '同步中…' : '与 WebDAV 同步（只同步统一收藏元数据）',
            onPressed: _pulling ? null : () => unawaited(_pull()),
            icon: _pulling
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.sync),
          ),
          IconButton(
            tooltip: '新建收藏夹',
            onPressed: _create,
            icon: const Icon(Icons.create_new_folder_outlined),
          ),
        ],
      ),
      body: Column(
        children: [
          // 明确提示：本页的「刷新」只做 WebDAV 元数据同步，不解析 TikTok 收藏。
          // 用户 2026-12-21 实测把「刷新」当收藏解析入口 → 永远没结果。
          Container(
            width: double.infinity,
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
            color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
            child: Text(
              '本页「同步」只拉 WebDAV 的统一收藏元数据；要解析 TikTok 收藏，'
              '请到 TikTok 收藏页点「打开网页 / 抓取」。',
              style: theme.textTheme.labelSmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          Expanded(
            child: _folders.isEmpty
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
          ),
        ],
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
  bool _selecting = false;
  final Set<String> _selected = <String>{};
  bool _caching = false;
  int _cacheDone = 0;
  int _cacheTotal = 0;

  bool get _allSelected =>
      _items.isNotEmpty && _items.every((item) => _selected.contains(item.key));

  @override
  void initState() {
    super.initState();
    _reload();
  }

  void _reload() {
    if (!mounted) return;
    final f = UnifiedFavRepo.folderById(widget.folderId);
    final items = List<PlaylistItem>.of(f?.items ?? const []);
    final keys = <String>{for (final item in items) item.key};
    setState(() {
      _items = items;
      _name = f?.name ?? '收藏夹';
      _selected.removeWhere((key) => !keys.contains(key));
      if (_items.isEmpty) {
        _selecting = false;
        _selected.clear();
      }
    });
  }

  void _setSelecting(bool value) {
    setState(() {
      _selecting = value;
      if (!value) _selected.clear();
    });
  }

  void _toggleSelect(PlaylistItem item) {
    setState(() {
      if (!_selected.remove(item.key)) {
        _selected.add(item.key);
      }
    });
  }

  void _toggleAll() {
    if (_items.isEmpty) return;
    final all = _allSelected;
    setState(() {
      if (all) {
        _selected.clear();
      } else {
        _selected.addAll(_items.map((item) => item.key));
      }
    });
  }

  List<PlaylistItem> _selectedInOrder() => [
    for (final item in _items)
      if (_selected.contains(item.key)) item,
  ];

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

  void _playSelected() {
    final entries = <QueueEntry>[];
    for (final item in _items) {
      if (!_selected.contains(item.key)) continue;
      final entry = item.toEntry();
      if (entry != null) entries.add(entry);
    }
    if (entries.isEmpty) {
      SmartDialog.showToast('所选条目里没有可播放的视频');
      return;
    }
    unawaited(openShortVideoQueue(entries, 0, replaceCurrent: true));
  }

  void _remove(PlaylistItem item) {
    UnifiedFavRepo.removeItem(widget.folderId, item.key);
    _reload();
  }

  void _removeSelected() {
    final selected = _selectedInOrder();
    if (selected.isEmpty) return;
    for (final item in selected) {
      UnifiedFavRepo.removeItem(widget.folderId, item.key);
    }
    setState(() {
      _selecting = false;
      _selected.clear();
    });
    _reload();
    SmartDialog.showToast('已移出 ${selected.length} 条');
  }

  void _addSelectedToPlaylist() {
    final selected = _selectedInOrder();
    if (selected.isEmpty) return;
    final added = ShortVideoPlaylistRepo.add(selected);
    if (added == 0) {
      SmartDialog.showToast('这些已经在播放列表里了');
      return;
    }
    final skipped = selected.length - added;
    SmartDialog.showToast(
      skipped > 0
          ? '已加入播放列表 $added 条，$skipped 条重复已跳过'
          : '已加入播放列表 $added 条',
    );
  }

  Future<void> _addSelectedToFolder() async {
    final selected = _selectedInOrder();
    if (selected.isEmpty) return;
    final folderId = await pickUnifiedFolder(context);
    if (folderId == null || !mounted) return;
    final added = UnifiedFavRepo.addItems(folderId, selected);
    if (added == 0) {
      SmartDialog.showToast('这些已经在目标收藏夹里了');
      return;
    }
    final skipped = selected.length - added;
    SmartDialog.showToast(
      skipped > 0
          ? '已加入收藏夹 $added 条，$skipped 条重复已跳过'
          : '已加入收藏夹 $added 条',
    );
  }

  Future<void> _cacheSelected() async {
    if (_caching) {
      SmartDialog.showToast('正在缓存中');
      return;
    }
    final selected = _selectedInOrder();
    if (selected.isEmpty) {
      SmartDialog.showToast('先选几条');
      return;
    }
    final videos = <ShortVideo>[
      for (final item in selected)
        if (item.type == 'short' && item.short != null) item.short!,
    ];
    final skippedUnsupported = selected.length - videos.length;
    if (videos.isEmpty) {
      SmartDialog.showToast('所选条目里没有可缓存的抖音/TikTok 视频');
      return;
    }
    ShortVideoMediaCache.beginManualCache(videos.map((video) => video.key));
    setState(() {
      _caching = true;
      _cacheDone = 0;
      _cacheTotal = videos.length;
    });
    var ok = 0;
    var skipped = 0;
    var failed = 0;
    var stopped = 0;
    var interrupted = false;
    final limit = ShortVideoMediaCache.limitBytes;
    final cookies = <String, String>{};
    try {
      for (var i = 0; i < videos.length; i++) {
        if (!mounted) break;
        final video = videos[i];
        final existing = await ShortVideoMediaCache.localPath(
          video,
          track: false,
        );
        if (existing != null) {
          skipped++;
          if (mounted) setState(() => _cacheDone = i + 1);
          continue;
        }
        if (await ShortVideoMediaCache.size() >= limit) {
          stopped = videos.length - i;
          break;
        }
        final platform =
            ShortVideoPlatform.fromId(video.platform) ??
            ShortVideoPlatform.douyin;
        var cookie = cookies[platform.cookieDomainNeedle];
        if (cookie == null) {
          cookie = await ShortVideoWeb.cookieHeader(
            platform.cookieDomainNeedle,
          );
          cookies[platform.cookieDomainNeedle] = cookie;
        }
        final stable = stableUrls(
          video,
          quality: stableQualityForCurrentDevice(),
        );
        final urls = <String>[
          if (platform == ShortVideoPlatform.tiktok) ...stable,
          if (video.playUrl.isNotEmpty) video.playUrl,
          if (platform != ShortVideoPlatform.tiktok) ...stable,
        ];
        final result = await ShortVideoMediaCache.download(
          video,
          urls: urls,
          userAgent: platform.userAgent,
          referer: platform.referer,
          cookie: cookie,
          appUserAgent: platform == ShortVideoPlatform.tiktok
              ? tiktokAppUserAgent
              : '',
        );
        if (!mounted) break;
        if (result.ok) {
          final saved = await ShortVideoMediaCache.localPath(
            video,
            track: false,
          );
          if (saved != null) {
            ok++;
          } else {
            failed++;
          }
        } else {
          failed++;
        }
        if (mounted) setState(() => _cacheDone = i + 1);
      }
      await ShortVideoMediaCache.enforceLimit();
    } catch (_) {
      interrupted = true;
    } finally {
      ShortVideoMediaCache.endManualCache();
    }
    if (!mounted) return;
    setState(() {
      _caching = false;
      _cacheDone = 0;
      _cacheTotal = 0;
    });
    final notes = <String>[
      '新增 $ok 条',
      if (skipped > 0) '已有 $skipped 条',
      if (failed > 0) '失败 $failed 条',
      if (stopped > 0) '上限已满剩 $stopped 条',
      if (skippedUnsupported > 0) '跳过非短视频 $skippedUnsupported 条',
    ];
    SmartDialog.showToast(
      interrupted
          ? '缓存中断，成功 $ok 条${skipped > 0 ? '，已有 $skipped 条' : ''}'
          : '缓存完成：${notes.join('，')}',
    );
  }

  ButtonStyle _batchButtonStyle({Color? foregroundColor}) =>
      OutlinedButton.styleFrom(
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        minimumSize: const Size(0, 34),
        padding: const EdgeInsets.symmetric(horizontal: 10),
        foregroundColor: foregroundColor,
      );

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final selectedCount = _selected.length;
    final bottomBar = _caching
        ? SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: [
                  Icon(
                    Icons.download_for_offline_outlined,
                    size: 18,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 8),
                  Text(
                    '缓存中 $_cacheDone/$_cacheTotal',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: theme.colorScheme.primary,
                    ),
                  ),
                ],
              ),
            ),
          )
        : _selecting
        ? (selectedCount == 0
              ? null
              : SafeArea(
                  top: false,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 12, 10),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '已选 $selectedCount 条',
                          style: theme.textTheme.labelMedium?.copyWith(
                            color: theme.colorScheme.primary,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          children: [
                            FilledButton.icon(
                              onPressed: _cacheSelected,
                              style: FilledButton.styleFrom(
                                visualDensity: VisualDensity.compact,
                                tapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                                minimumSize: const Size(0, 34),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                              ),
                              icon: const Icon(
                                Icons.download_for_offline_outlined,
                                size: 18,
                              ),
                              label: const Text('批量缓存'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _removeSelected,
                              style: _batchButtonStyle(
                                foregroundColor: theme.colorScheme.error,
                              ),
                              icon: const Icon(
                                Icons.remove_circle_outline,
                                size: 18,
                              ),
                              label: Text('移出 $selectedCount 条'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _addSelectedToPlaylist,
                              style: _batchButtonStyle(),
                              icon: const Icon(Icons.playlist_add, size: 18),
                              label: const Text('加入播放列表'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _addSelectedToFolder,
                              style: _batchButtonStyle(),
                              icon: const Icon(
                                Icons.drive_file_move_outline,
                                size: 18,
                              ),
                              label: const Text('加入收藏夹'),
                            ),
                            OutlinedButton.icon(
                              onPressed: _playSelected,
                              style: _batchButtonStyle(),
                              icon: const Icon(Icons.playlist_play, size: 18),
                              label: Text('播放所选 $selectedCount 条'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ))
        : SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: FilledButton.icon(
                onPressed: _items.isEmpty ? null : () => _play(0),
                icon: const Icon(Icons.play_arrow),
                label: Text('播放全部 ${_items.length} 条'),
              ),
            ),
          );
    return Scaffold(
      appBar: AppBar(
        title: Text('$_name（${_items.length}）'),
        actions: [
          if (_selecting)
            TextButton(
              onPressed: _items.isEmpty ? null : _toggleAll,
              child: Text(_allSelected ? '取消全选' : '全选'),
            ),
          IconButton(
            tooltip: _selecting ? '退出多选' : '多选',
            onPressed: _items.isEmpty && !_selecting
                ? null
                : () => _setSelecting(!_selecting),
            icon: Icon(_selecting ? Icons.close : Icons.checklist),
          ),
        ],
      ),
      body: _items.isEmpty
          ? Center(child: Text('这个收藏夹还是空的', style: theme.textTheme.bodyMedium))
          : ListView.builder(
              itemCount: _items.length,
              itemBuilder: (c, i) {
                final item = _items[i];
                final checked = _selected.contains(item.key);
                return ListTile(
                  selected: _selecting && checked,
                  onTap: () => _selecting ? _toggleSelect(item) : _play(i),
                  onLongPress: () {
                    if (!_selecting) _setSelecting(true);
                    _toggleSelect(item);
                  },
                  leading: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_selecting)
                        Padding(
                          padding: const EdgeInsets.only(right: 6),
                          child: Icon(
                            checked
                                ? Icons.check_circle
                                : Icons.radio_button_unchecked,
                            size: 22,
                            color: checked
                                ? theme.colorScheme.primary
                                : theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(6),
                        child: SizedBox(
                          width: 48,
                          height: 64,
                          child: item.cover.isEmpty
                              ? Container(
                                  color: theme.dividerColor.withValues(
                                    alpha: 0.1,
                                  ),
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
                    ],
                  ),
                  title: Text(item.title, maxLines: 2, overflow: TextOverflow.ellipsis),
                  subtitle: Text(
                    '${item.platformLabel} · ${item.durationText}'
                    '${item.author.isEmpty ? '' : ' · ${item.author}'}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: _selecting
                      ? null
                      : IconButton(
                          tooltip: '移出',
                          visualDensity: VisualDensity.compact,
                          onPressed: () => _remove(item),
                          icon: const Icon(
                            Icons.remove_circle_outline,
                            size: 18,
                          ),
                        ),
                );
              },
            ),
      bottomNavigationBar: bottomBar,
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
