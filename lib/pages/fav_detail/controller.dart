import 'dart:async';

import 'package:PiliPlus/common/widgets/dialog/dialog.dart';
import 'package:PiliPlus/http/fav.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/models/common/fav_order_type.dart';
import 'package:PiliPlus/models/common/video/source_type.dart';
import 'package:PiliPlus/models_new/fav/fav_detail/data.dart';
import 'package:PiliPlus/models_new/fav/fav_detail/media.dart';
import 'package:PiliPlus/models_new/fav/fav_folder/list.dart';
import 'package:PiliPlus/pages/common/common_list_controller.dart';
import 'package:PiliPlus/pages/common/multi_select/base.dart';
import 'package:PiliPlus/pages/common/multi_select/multi_select_controller.dart';
import 'package:PiliPlus/pages/common/page_order/page_order_mixin.dart';
import 'package:PiliPlus/pages/douyin/playlist.dart';
import 'package:PiliPlus/pages/douyin/unified_favorites.dart';
import 'package:PiliPlus/pages/fav_sort/view.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/extension/scroll_controller_ext.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter/widgets.dart' show Text, ValueChanged;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';

mixin BaseFavController
    on
        CommonListController<FavDetailData, FavDetailItemModel>,
        DeleteItemMixin<FavDetailData, FavDetailItemModel> {
  bool get isOwner;
  int get mediaId;

  ValueChanged<int>? updateCount;

  void onViewFav(FavDetailItemModel item, int? index);

  /// 收藏夹里哪些条目能直接进混合播放列表：
  /// 普通视频（有 bvid），排除音频、PGC 和已删除条目。
  /// cid 不是硬条件：收藏接口没带 first_cid 时，播放侧会回查 videoIntro。
  static bool canAddToPlaylist(FavDetailItemModel item) {
    if (item.bvid == null || item.bvid!.isEmpty) return false;
    if (item.type == 12 || item.type == 24) return false;
    if (item.attr == 1 || item.attr == 9) return false;
    return true;
  }

  List<PlaylistItem> playlistItemsOf(Iterable<FavDetailItemModel> items) {
    final result = <PlaylistItem>[];
    final seen = <String>{};
    for (final item in items) {
      if (!canAddToPlaylist(item)) continue;
      final bvid = item.bvid!;
      if (!seen.add(bvid)) continue;
      final title = (item.title ?? '').trim();
      result.add(
        PlaylistItem.fromBili(
          bvid: bvid,
          cid: item.ugc?.firstCid,
          title: title.isEmpty ? '视频' : title,
          author: (item.upper?.name ?? '').trim(),
          cover: item.cover ?? '',
          durationMs: (item.duration ?? 0) * 1000,
        ),
      );
    }
    return result;
  }

  /// 单选 / 多选共用入口：把能播的条目加进 B 站·抖音·TikTok 混排列表。
  void addToPlaylist(Iterable<FavDetailItemModel> items) {
    final list = playlistItemsOf(items);
    if (list.isEmpty) {
      SmartDialog.showToast('没有可加入播放列表的视频');
      return;
    }
    final added = ShortVideoPlaylistRepo.add(list);
    if (added == 0) {
      SmartDialog.showToast('这些已经在播放列表里了');
      return;
    }
    final skipped = list.length - added;
    SmartDialog.showToast(
      skipped > 0 ? '已加入 $added 条，$skipped 条重复已跳过' : '已加入 $added 条',
    );
  }

  void addCheckedToPlaylist() {
    final checked =
        loadingState.value.dataOrNull
            ?.where((item) => item.checked)
            .toList(growable: false) ??
        const <FavDetailItemModel>[];
    if (checked.isEmpty) {
      SmartDialog.showToast('先选几条');
      return;
    }
    addToPlaylist(checked);
  }

  /// B 站视频加进「统一收藏」（抖音/TikTok/B站长期混存的一份收藏夹）。
  void addToUnifiedTo(Iterable<FavDetailItemModel> items, String folderId) {
    final list = playlistItemsOf(items);
    if (list.isEmpty) {
      SmartDialog.showToast('没有可加入统一收藏的视频');
      return;
    }
    final added = UnifiedFavRepo.addItems(folderId, list);
    if (added == 0) {
      SmartDialog.showToast('这些已经在统一收藏里了');
      return;
    }
    final skipped = list.length - added;
    SmartDialog.showToast(
      skipped > 0 ? '已加入统一收藏 $added 条，$skipped 条重复已跳过' : '已加入统一收藏 $added 条',
    );
  }

  void addCheckedToUnifiedTo(String folderId) {
    final checked =
        loadingState.value.dataOrNull
            ?.where((item) => item.checked)
            .toList(growable: false) ??
        const <FavDetailItemModel>[];
    if (checked.isEmpty) {
      SmartDialog.showToast('先选几条');
      return;
    }
    addToUnifiedTo(checked, folderId);
  }

  Future<void> onCancelFav(int index, int id, int type) async {
    final res = await FavHttp.favVideo(
      resources: '$id:$type',
      delIds: mediaId.toString(),
    );
    if (res.isSuccess) {
      loadingState
        ..value.data!.removeAt(index)
        ..refresh();
      updateCount?.call(1);
      SmartDialog.showToast('取消收藏');
    } else {
      res.toast();
    }
  }

  @override
  void onRemove() {
    showConfirmDialog(
      context: Get.context!,
      title: const Text('提示'),
      content: const Text('确认删除所选收藏吗？'),
      onConfirm: () async {
        final removeList = allChecked.toSet();
        final res = await FavHttp.favVideo(
          resources: removeList
              .map((item) => '${item.id}:${item.type}')
              .join(','),
          delIds: mediaId.toString(),
        );
        if (res.isSuccess) {
          updateCount?.call(removeList.length);
          afterDelete(removeList);
          SmartDialog.showToast('取消收藏');
        } else {
          res.toast();
        }
      },
    );
  }
}

class FavDetailController
    extends MultiSelectController<FavDetailData, FavDetailItemModel>
    with BaseFavController, PageOrderMixin {
  @override
  late int mediaId;
  late String heroTag;
  final Rx<FavFolderInfo> folderInfo = FavFolderInfo().obs;
  final RxBool _isOwner = false.obs;
  final Rx<FavOrderType> order = FavOrderType.mtime.obs;

  @override
  bool get isOwner => _isOwner.value;

  late final account = Accounts.main;

  late double dx = 0;
  late final RxBool isPlayAll = Pref.enablePlayAll.obs;

  void setIsPlayAll(bool isPlayAll) {
    if (this.isPlayAll.value == isPlayAll) return;
    this.isPlayAll.value = isPlayAll;
    GStorage.setting.put(SettingBoxKey.enablePlayAll, isPlayAll);
  }

  @override
  int get count => folderInfo.value.mediaCount;

  @override
  int get ps => _ps;

  static const _ps = 20;

  @override
  void onInit() {
    super.onInit();

    mediaId = int.parse(Get.parameters['mediaId']!);
    heroTag = Get.parameters['heroTag']!;

    queryData();
  }

  @override
  bool get hasFooter => true;

  @override
  List<FavDetailItemModel>? getDataList(FavDetailData response) {
    if (pageDesc) {
      if (page == 1) {
        isEnd = true;
      }
    } else if (response.hasMore == false) {
      isEnd = true;
    }
    return response.medias;
  }

  @override
  void checkIsEnd(int length) {
    if (length >= folderInfo.value.mediaCount) {
      isEnd = true;
    }
  }

  @override
  bool customHandleResponse(bool isRefresh, Success<FavDetailData> response) {
    if (isRefresh) {
      FavDetailData data = response.response;
      folderInfo.value = data.info!;
      _isOwner.value = data.info?.mid == account.mid;
    }
    return false;
  }

  @override
  ValueChanged<int>? get updateCount =>
      (count) => folderInfo
        ..value.mediaCount -= count
        ..refresh();

  @override
  Future<LoadingState<FavDetailData>> customGetData() =>
      FavHttp.userFavFolderDetail(
        pn: page,
        ps: _ps,
        mediaId: mediaId,
        order: order.value,
        pageDesc: pageDesc,
      );

  void toViewPlayAll() {
    if (loadingState.value case Success(:final response)) {
      if (response == null || response.isEmpty) return;

      for (FavDetailItemModel element in response) {
        if (element.ugc?.firstCid == null) {
          continue;
        } else {
          onViewFav(element, null);
          break;
        }
      }
    }
  }

  @override
  Future<void> onReload() {
    scrollController.jumpToTop();
    return super.onReload();
  }

  Future<void> onFav(bool isFav) async {
    if (!account.isLogin) {
      SmartDialog.showToast('账号未登录');
      return;
    }
    final res = isFav
        ? await FavHttp.unfavFavFolder(mediaId)
        : await FavHttp.favFavFolder(mediaId);

    if (res.isSuccess) {
      folderInfo
        ..value.favState = isFav ? 0 : 1
        ..refresh();
      SmartDialog.showToast('${isFav ? '取消' : ''}收藏成功');
    } else {
      res.toast();
    }
  }

  Future<void> cleanFav() async {
    final res = await FavHttp.cleanFav(mediaId: mediaId);
    if (res.isSuccess) {
      SmartDialog.showToast('清除成功');
      Timer(const Duration(milliseconds: 200), onReload);
    } else {
      res.toast();
    }
  }

  void onSort() {
    if (loadingState.value case Success(:final response)) {
      if (response != null && response.isNotEmpty) {
        if (folderInfo.value.mediaCount > 1000) {
          SmartDialog.showToast('内容太多啦！超过1000不支持排序');
          return;
        }
        Get.to(FavSortPage(favDetailController: this));
      }
    }
  }

  @override
  void onViewFav(FavDetailItemModel item, int? index) {
    final folder = folderInfo.value;
    // TODO: dimension
    PageUtils.toVideoPage(
      bvid: item.bvid,
      cid: item.ugc!.firstCid!,
      cover: item.cover,
      title: item.title,
      extraArguments: isPlayAll.value
          ? {
              'sourceType': SourceType.fav,
              'mediaId': folder.id,
              'oid': item.id,
              'favTitle': folder.title,
              'count': folder.mediaCount,
              'desc': !pageDesc,
              if (index != null) 'isContinuePlaying': index != 0,
              'isOwner': isOwner,
            }
          : null,
    );
  }
}
