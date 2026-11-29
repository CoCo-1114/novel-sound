/// 频道的名称、顺序和可见性由书源提供。
library;

import 'package:flutter/foundation.dart';

/// 频道路由使用的内容类型。
const int kChannelRecommend = 2;
const int kChannelVideo = 4;
const int kChannelVideoEpisode = 8;
const int kChannelVideoFeed = 16;
const int kChannelRecent = 18;
const int kChannelDynamicComic = 24;
const int kChannelFollow = 30;

/// 一个服务端下发的频道。
@immutable
class ChannelTab {
  const ChannelTab({required this.type, required this.title});

  /// 服务端 `tab_type`。
  final int type;

  /// 服务端 `title`（官方为 null 时落成空串）。
  final String title;

  /// 「最近」与「收藏」的数据来自设备自身（历史 / 书架），不是 feed。
  bool get isLocal => type == kChannelRecent || type == kChannelFollow;

  @override
  String toString() => 'ChannelTab($type, "$title")';

  /// 官方中文名 -> `tab_type`。表里没有的名字返回 null（调用方决定怎么处理）。
  static int? typeOf(String name) => switch (name.trim()) {
    '推荐' => kChannelVideoFeed,
    '看剧' => kChannelVideoEpisode,
    '漫剧' => kChannelDynamicComic,
    '最近' => kChannelRecent,
    '收藏' => kChannelFollow,
    _ => null,
  };

  /// 解析 `BookstoreTabResponse`。
  ///
  /// 与官方一致的三点：按 `tab_item` 原序、`title` 缺失落空串、
  /// 没有可用 `tab_type` 的条目直接丢弃（官方只按存在与否处理，
  /// 本地多做一步类型校验，避免把脏数据变成乱码频道）。
  static List<ChannelTab> listFromPayload(dynamic payload) =>
      ChannelTable.fromPayload(payload).tabs;
}

/// 书源提供的频道列表和默认选中下标。
class ChannelTable {
  const ChannelTable({required this.tabs, this.defaultIndex = -1});

  static const ChannelTable empty = ChannelTable(tabs: []);

  /// `tab_item`，按服务端原序。
  final List<ChannelTab> tabs;

  /// 默认选中下标，缺省或非法时为 -1。
  final int defaultIndex;

  factory ChannelTable.fromPayload(dynamic payload) {
    if (payload is! Map) return empty;
    final code = payload['code'];
    if (code is num && code != 0 && code != 200) return empty;
    final data = payload['data'];
    if (data is! Map) return empty;
    final items = data['tab_item'];
    if (items is! List) return empty;
    final out = <ChannelTab>[];
    for (final raw in items) {
      if (raw is! Map) continue;
      final type = _intOf(raw['tab_type']);
      if (type == null) continue;
      out.add(ChannelTab(type: type, title: raw['title']?.toString() ?? ''));
    }
    return ChannelTable(
      tabs: List.unmodifiable(out),
      defaultIndex: _intOf(data['tab_index']) ?? -1,
    );
  }
}

int? _intOf(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  if (value is String) return int.tryParse(value.trim());
  return null;
}
