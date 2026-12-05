import 'dart:async';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter_lucide/flutter_lucide.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/book_comment.dart';
import '../../models/comment_emoji.dart';
import '../../models/comment_reply.dart';
import '../../services/poster_cache.dart';
import '../comment_body.dart';
import '../comment_images.dart';
import '../comment_thread.dart';
import '../copyable_text.dart';
import '../home/home_design.dart';
import 'detail_sections.dart';

/// Loads the replies to one review.
typedef ReviewReplyLoader = Future<CommentReplyPage> Function(String commentId);

const _reviewAvatarSize = 26.0;
const _avatarGap = 8.0;
const _reviewGap = 12.0;

class DetailCommentTile extends StatefulWidget {
  final BookComment comment;
  final ReviewReplyLoader? replyLoader;

  /// Clamp for the review body; null shows the full text (the sheet).
  final int? maxTextLines;

  const DetailCommentTile({
    super.key,
    required this.comment,
    this.replyLoader,
    this.maxTextLines,
  });

  @override
  State<DetailCommentTile> createState() => _DetailCommentTileState();
}

class _DetailCommentTileState extends State<DetailCommentTile> {
  CommentReplyPage? _replies;
  bool _expanded = false;
  bool _loading = false;
  bool _failed = false;

  Future<void> _toggleReplies() async {
    if (_loading) return;
    if (_replies != null) {
      setState(() => _expanded = !_expanded);
      return;
    }
    final loader = widget.replyLoader;
    if (loader == null) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final page = await loader(widget.comment.id);
      if (!mounted) return;
      // A mismatched upstream namespace returns a successful empty response.
      // Keep the original count visible so the reader can retry.
      setState(() {
        _replies = page.isEmpty ? null : page;
        _expanded = page.isNotEmpty;
        _failed = page.isEmpty;
        _loading = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final comment = widget.comment;
    final loaded = _replies;
    final replyCount = loaded != null && loaded.totalCount > 0
        ? loaded.totalCount
        : comment.replyCount;
    final canExpand = widget.replyLoader != null && replyCount > 0;
    final authorStyle = TextStyle(
      color: palette.muted,
      fontSize: 12.5,
      fontWeight: FontWeight.w600,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: _reviewGap / 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _ReviewRow(
            palette: palette,
            avatar: comment.userAvatar,
            avatarSize: _reviewAvatarSize,
            author: Row(
              children: [
                Flexible(
                  child: Text(
                    comment.userName.isEmpty ? '读者' : comment.userName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: authorStyle,
                  ),
                ),
                if (comment.score > 0) ...[
                  const SizedBox(width: 8),
                  DetailStarRow(stars: comment.stars, size: 10),
                ],
              ],
            ),
            readLabel: comment.readDurationLabel,
            text: comment.text,
            emoji: comment.emoji,
            textKey: ValueKey('detail_review_text_${comment.id}'),
            maxTextLines: widget.maxTextLines,
            imageUrls: comment.imageUrls,
            time: comment.paragraphTime(),
            diggCount: comment.diggCount,
            readOnlyReplyCount: canExpand ? 0 : replyCount,
          ),
          if (canExpand)
            Padding(
              padding: const EdgeInsets.only(
                left: _reviewAvatarSize + _avatarGap,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (_expanded && loaded != null) ...[
                    Column(
                      key: ValueKey('detail_replies_${comment.id}'),
                      children: [
                        for (final reply in loaded.replies)
                          Padding(
                            padding: const EdgeInsets.only(top: _reviewGap),
                            child: _ReviewRow(
                              palette: palette,
                              avatar: reply.userAvatar,
                              avatarSize: 22,
                              author: CommentReplyAuthor(
                                userName: reply.userName,
                                replyToUserName: reply.replyToUserName,
                                style: authorStyle,
                              ),
                              text: reply.text,
                              emoji: reply.emoji,
                              textKey: ValueKey(
                                'detail_reply_text_${reply.id}',
                              ),
                              imageUrls: reply.imageUrls,
                              time: reply.displayTime(),
                              diggCount: reply.diggCount,
                            ),
                          ),
                      ],
                    ),
                    if (loaded.hasMore)
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text(
                          '仅显示部分回复',
                          style: TextStyle(
                            color: palette.muted,
                            fontSize: 11.5,
                          ),
                        ),
                      ),
                  ],
                  if (_failed)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(
                        '回复加载失败',
                        key: ValueKey('detail_reply_error_${comment.id}'),
                        style: TextStyle(color: palette.muted, fontSize: 11.5),
                      ),
                    ),
                  CommentReplyToggle(
                    key: ValueKey('detail_reply_toggle_${comment.id}'),
                    count: replyCount,
                    expanded: _expanded,
                    loading: _loading,
                    color: palette.ink,
                    onTap: () => unawaited(_toggleReplies()),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _ReviewRow extends StatelessWidget {
  const _ReviewRow({
    required this.palette,
    required this.avatar,
    required this.avatarSize,
    required this.author,
    this.readLabel = '',
    required this.text,
    this.emoji,
    required this.textKey,
    this.maxTextLines,
    required this.imageUrls,
    required this.time,
    required this.diggCount,
    this.readOnlyReplyCount = 0,
  });

  final HomePalette palette;
  final String avatar;
  final double avatarSize;
  final Widget author;
  final String readLabel;
  final String text;
  final CommentEmoji? emoji;
  final Key textKey;
  final int? maxTextLines;
  final List<String> imageUrls;
  final String time;
  final int diggCount;
  final int readOnlyReplyCount;

  @override
  Widget build(BuildContext context) {
    final fallback = ColoredBox(
      color: palette.soft,
      child: Icon(
        LucideIcons.user,
        size: avatarSize * 0.54,
        color: palette.muted,
      ),
    );
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        ClipOval(
          child: SizedBox.square(
            dimension: avatarSize,
            child: avatar.isEmpty
                ? fallback
                : CachedNetworkImage(
                    cacheManager: PosterCache.instance,
                    imageUrl: avatar,
                    fit: BoxFit.cover,
                    memCacheWidth: (avatarSize * 2).round(),
                    errorWidget: (context, _, _) => fallback,
                  ),
          ),
        ),
        const SizedBox(width: _avatarGap),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              author,
              const SizedBox(height: 6),
              if (readLabel.isNotEmpty) ...[
                Text(
                  readLabel,
                  style: TextStyle(
                    color: palette.muted,
                    fontSize: 11,
                    height: 1.3,
                  ),
                ),
                const SizedBox(height: 6),
              ],
              if (text.isNotEmpty)
                CopyableText(
                  text,
                  child: CommentBody(
                    text,
                    emoji: emoji,
                    textKey: textKey,
                    maxLines: maxTextLines,
                    overflow: maxTextLines == null
                        ? TextOverflow.visible
                        : TextOverflow.ellipsis,
                    style: TextStyle(
                      color: palette.ink,
                      fontSize: 13.5,
                      height: 1.65,
                    ),
                  ),
                ),
              if (imageUrls.isNotEmpty) ...[
                if (text.isNotEmpty) const SizedBox(height: 8),
                CommentImages(imageUrls: imageUrls),
              ],
              const SizedBox(height: 10),
              CommentActivity(
                time: time,
                diggCount: diggCount,
                color: palette.muted,
                readOnlyReplyCount: readOnlyReplyCount,
              ),
            ],
          ),
        ),
      ],
    );
  }
}
