/// Replies to a book review, from `/api/v1/comments/{id}/replies`.
///
/// The endpoint requires all three of `comment_id`, `group_id` and `book_id`;
/// omitting any of them answers 400. Each entry nests its body under `Common`
/// (capital C), like the paragraph-comment service.
///
/// Note: why replies need a separate call — see
/// .agents/notes/implemented/feature/2026-09-11-discovery-pages.md
library;

import 'comment_emoji.dart';
import 'comment_image.dart';
import 'comment_time.dart';

class CommentReply {
  const CommentReply({
    this.id = '',
    this.text = '',
    this.emoji,
    this.imageUrls = const [],
    this.userName = '',
    this.userAvatar = '',
    this.replyToUserName = '',
    this.diggCount = 0,
    this.createdAt,
    this.timeLabel = '',
  });

  final String id;
  final String text;
  final CommentEmoji? emoji;
  final List<String> imageUrls;
  final String userName;
  final String userAvatar;
  final String replyToUserName;
  final int diggCount;
  final DateTime? createdAt;
  final String timeLabel;

  bool get isEmpty => text.trim().isEmpty && imageUrls.isEmpty;

  /// Relative publish time, matching the review list.
  String relativeTime({DateTime? now}) => timeLabel.isNotEmpty
      ? timeLabel
      : formatCommentRelativeTime(createdAt, now: now);

  String displayTime({DateTime? now}) =>
      timeLabel.isNotEmpty ? timeLabel : formatCommentDate(createdAt, now: now);

  static CommentReply? fromRaw(dynamic raw) {
    if (raw is! Map) return null;
    final common = raw['Common'] ?? raw['common'];
    if (common is! Map) return null;
    final content = common['content'];
    final text = content is Map ? _string(content['text']) : '';
    final imageList = content is Map ? content['image_data_list'] : null;
    final imageUrls = parseCommentImageUrls(
      imageList is Map ? imageList['image_data'] : null,
    );
    if (text.isEmpty && imageUrls.isEmpty) return null;
    final user = common['user_info'];
    final base = user is Map ? user['base_info'] : null;
    final baseMap = base is Map ? base : const {};
    final stat = raw['stat'];
    final statMap = stat is Map ? stat : const {};
    return CommentReply(
      id: _string(raw['reply_id']),
      text: text,
      imageUrls: imageUrls,
      userName: _string(baseMap['user_name']),
      userAvatar: _string(baseMap['user_avatar']),
      replyToUserName: _replyToUserName(raw, common),
      diggCount: _int(statMap['digg_count']),
      createdAt: parseCommentTimestamp(common['create_timestamp']),
    );
  }
}

String _replyToUserName(Map reply, Map common) {
  for (final source in [reply, common]) {
    final name = _string(source['reply_to_reply_username']);
    if (name.isNotEmpty) return name;
  }
  for (final key in ['reply_to_reply_user_info', 'reply_to_user_info']) {
    for (final source in [reply, common]) {
      final user = source[key];
      if (user is! Map) continue;
      final base = user['base_info'];
      final name = _string(base is Map ? base['user_name'] : user['user_name']);
      if (name.isNotEmpty) return name;
    }
  }
  return '';
}

/// A page of replies plus whether more remain.
class CommentReplyPage {
  const CommentReplyPage({
    this.replies = const [],
    this.totalCount = 0,
    this.hasMore = false,
    this.cursor = '',
  });

  static const empty = CommentReplyPage();

  final List<CommentReply> replies;
  final int totalCount;
  final bool hasMore;
  final String cursor;

  bool get isEmpty => replies.isEmpty;
  bool get isNotEmpty => replies.isNotEmpty;

  String get headerLabel => totalCount > 0 ? '共 $totalCount 条回复' : '回复';

  static CommentReplyPage fromPayload(Map<String, dynamic> payload) {
    final code = payload['code'];
    if (code != null && code != 0 && code != 200) return empty;
    final data = payload['data'];
    if (data is! Map) return empty;
    final replies = <CommentReply>[];
    final raw = data['reply_list'];
    if (raw is List) {
      for (final entry in raw) {
        final reply = CommentReply.fromRaw(entry);
        if (reply != null) replies.add(reply);
      }
    }
    // 短剧使用 common_list_info，小说旧接口使用 comment_list_info。
    final info = data['common_list_info'] ?? data['comment_list_info'];
    final infoMap = info is Map ? info : const {};
    return CommentReplyPage(
      replies: List.unmodifiable(replies),
      totalCount: _int(infoMap['total']),
      hasMore: infoMap['has_more'] == true,
      cursor: _string(infoMap['cursor']),
    );
  }
}

String _string(dynamic value) => value == null ? '' : '$value'.trim();

int _int(dynamic value) {
  if (value is int) return value;
  if (value is num) return value.isFinite ? value.toInt() : 0;
  if (value is String) return int.tryParse(value.trim()) ?? 0;
  return 0;
}
