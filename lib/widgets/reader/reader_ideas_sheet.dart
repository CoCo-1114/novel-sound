import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_lucide/flutter_lucide.dart';

import '../../models/book_comment.dart';
import '../../models/chapter_ideas.dart';
import '../../models/comment_reply.dart';
import '../../services/reader_preferences.dart';
import '../comment_body.dart';
import '../comment_images.dart';
import '../comment_thread.dart';
import '../home/home_design.dart';
import 'reader_theme.dart';

/// Comments for the paragraph whose bubble was tapped.
///
/// Note: the supplied official screenshot defines the sheet layout — see
/// .agents/notes/implemented/feature/2026-09-11-reader-paragraph-bubble.md
class ReaderIdeasSheet extends StatefulWidget {
  final ChapterIdeas ideas;

  /// Loads one page of comments. The cursor is null on the first request.
  final Future<BookCommentPage> Function(
    ParagraphIdeas paragraph,
    String? cursor,
  )
  loadComments;
  final ReaderThemePreset preset;
  final int? initialParaIndex;

  /// Loads a comment's replies on first expand; null disables the affordance.
  ///
  /// Replies are read-only here for the same reason as the detail page: the
  /// backend exposes counts but no reaction writes (issue #95).
  final Future<CommentReplyPage> Function(String commentId)? replyLoader;
  final Future<CommentReplyPage> Function(String commentId, String cursor)?
  loadMoreReplies;

  const ReaderIdeasSheet({
    super.key,
    required this.ideas,
    required this.loadComments,
    required this.preset,
    this.initialParaIndex,
    this.replyLoader,
    this.loadMoreReplies,
  });

  @override
  State<ReaderIdeasSheet> createState() => _ReaderIdeasSheetState();
}

class _ReaderIdeasSheetState extends State<ReaderIdeasSheet> {
  ParagraphIdeas? _paragraph;
  BookCommentPage? _page;

  /// Lifecycle of the next page: nothing in flight ([_MoreStatus.idle]), the
  /// request is out ([_MoreStatus.fetching]), the result is waiting for the
  /// fling to end ([_MoreStatus.held]), or the last request failed
  /// ([_MoreStatus.failed]).
  _MoreStatus _moreStatus = _MoreStatus.idle;
  BookCommentPage? _heldPage;

  bool _loading = false;
  bool _failed = false;
  final ScrollController _scroll = ScrollController();

  Color get _textColor =>
      widget.preset.isDark ? widget.preset.textColor : const Color(0xFF111111);

  Color get _mutedColor => const Color(0xFF999999);

  bool get _nearEnd => _scroll.hasClients && _scroll.position.extentAfter < 400;

  @override
  void initState() {
    super.initState();
    final paragraphs = widget.ideas.withIdeas;
    if (paragraphs.isEmpty) return;
    _paragraph = paragraphs.firstWhere(
      (paragraph) => paragraph.paraIndex == widget.initialParaIndex,
      orElse: () => paragraphs.first,
    );
    unawaited(_load());
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  /// Pagination runs on scroll notifications only. The request goes out as soon
  /// as the footer comes into view, hiding the network latency under the
  /// ongoing motion; the append itself waits for the motion to stop — laying
  /// out twenty fresh rows mid-fling shows up as a dropped frame (measured
  /// 28-41ms in the frame-cost test).
  bool _onScrollNotification(ScrollNotification notification) {
    if (notification is ScrollEndNotification) {
      unawaited(_settleAfterScroll());
    } else if (_moreStatus == _MoreStatus.idle &&
        _page != null &&
        _page!.hasMore &&
        notification.metrics.extentAfter < 400) {
      unawaited(_fetchNextPage());
    }
    return false;
  }

  /// Runs once the motion has stopped: apply a held page, then keep feeding
  /// pages while the reader stays parked near the end of the list.
  Future<void> _settleAfterScroll() async {
    if (!mounted) return;
    if (_moreStatus == _MoreStatus.held) {
      final held = _heldPage!;
      _heldPage = null;
      setState(() {
        _mergePage(held);
        _moreStatus = _MoreStatus.idle;
      });
    }
    // After the first page the list may not be built yet at this point (the
    // spinner shows instead), so the near-end check waits for the next frame.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (_moreStatus == _MoreStatus.idle &&
          _page != null &&
          _page!.hasMore &&
          _nearEnd) {
        unawaited(_fetchNextPage());
      }
    });
  }

  Future<void> _load() async {
    final paragraph = _paragraph;
    if (paragraph == null || _loading) return;
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final page = await widget.loadComments(paragraph, null);
      if (!mounted) return;
      setState(() {
        _page = page;
        _loading = false;
      });
      unawaited(_settleAfterScroll());
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _failed = true;
        _loading = false;
      });
    }
  }

  Future<void> _fetchNextPage() async {
    final paragraph = _paragraph;
    final page = _page;
    if (paragraph == null || page == null || !page.hasMore) return;
    // failed means the retry button asked for this same page again.
    if (_moreStatus == _MoreStatus.fetching ||
        _moreStatus == _MoreStatus.held ||
        _loading) {
      return;
    }
    setState(() => _moreStatus = _MoreStatus.fetching);
    try {
      final next = await widget.loadComments(
        paragraph,
        page.nextCursor ?? '${page.nextOffset}',
      );
      if (!mounted) return;
      if (Scrollable.recommendDeferredLoadingForContext(context) && _nearEnd) {
        // Still flinging fast: hold the rows so the append lands in an idle
        // frame. The spinner keeps turning as the "more coming" signal.
        setState(() {
          _heldPage = next;
          _moreStatus = _MoreStatus.held;
        });
        return;
      }
      setState(() {
        _mergePage(next);
        _moreStatus = _MoreStatus.idle;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() => _moreStatus = _MoreStatus.failed);
    }
  }

  /// Upstream pages never overlap, but a defensive merge keeps the list stable
  /// if the backend ever echoes the last item. Called inside setState.
  void _mergePage(BookCommentPage next) {
    final page = _page!;
    final seen = page.comments.map((c) => c.id).toSet();
    _page = BookCommentPage(
      comments: List.unmodifiable([
        ...page.comments,
        ...next.comments.where((c) => !seen.contains(c.id)),
      ]),
      totalCount: next.totalCount > 0 ? next.totalCount : page.totalCount,
      hasMore: next.hasMore,
      nextOffset: next.nextOffset,
      nextCursor: next.nextCursor,
    );
  }

  @override
  Widget build(BuildContext context) {
    final total = (_page?.totalCount ?? 0) > 0
        ? _page!.totalCount
        : _paragraph?.count ?? 0;
    return SafeArea(
      top: false,
      child: Column(
        children: [
          SizedBox(
            height: 56,
            child: Stack(
              alignment: Alignment.center,
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 56),
                  child: Text(
                    '$total条评论',
                    key: const Key('reader-ideas-title'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: _textColor,
                      fontSize: 17,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 4),
                    child: IconButton(
                      key: const Key('reader-ideas-close'),
                      tooltip: '收起评论',
                      onPressed: () => Navigator.pop(context),
                      color: _textColor,
                      iconSize: 26,
                      icon: const Icon(LucideIcons.chevron_down),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(child: _commentArea()),
        ],
      ),
    );
  }

  Widget _commentArea() {
    if (_loading) {
      return Center(
        child: SizedBox.square(
          dimension: 20,
          child: CircularProgressIndicator(strokeWidth: 2, color: _mutedColor),
        ),
      );
    }
    if (_failed) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('评论加载失败', style: TextStyle(color: _mutedColor, fontSize: 13)),
            TextButton(
              onPressed: _load,
              child: Text('重试', style: TextStyle(color: _textColor)),
            ),
          ],
        ),
      );
    }
    final comments = _page?.comments ?? const <BookComment>[];
    if (comments.isEmpty) {
      return Center(
        child: Text(
          _paragraph == null ? '本章还没有段评' : '暂无评论',
          style: TextStyle(color: _mutedColor, fontSize: 13),
        ),
      );
    }
    return NotificationListener<ScrollNotification>(
      onNotification: _onScrollNotification,
      child: ListView.builder(
        key: const Key('reader-ideas-comments'),
        controller: _scroll,
        padding: const EdgeInsets.fromLTRB(16, 10, 16, 20),
        // One extra footer slot while more pages exist or the last fetch failed.
        itemCount:
            comments.length +
            ((_page!.hasMore || _moreStatus == _MoreStatus.failed) ? 1 : 0),
        addAutomaticKeepAlives: false,
        itemBuilder: (context, index) {
          if (index >= comments.length) {
            return _moreFooter();
          }
          return _CommentRow(
            comment: comments[index],
            textColor: _textColor,
            mutedColor: _mutedColor,
            replyLoader: widget.replyLoader,
            loadMoreReplies: widget.loadMoreReplies,
          );
        },
      ),
    );
  }

  /// Bottom slot: a thin spinner while the next page loads, a retry label when
  /// it failed, nothing when the paragraph is exhausted.
  Widget _moreFooter() {
    if (_moreStatus == _MoreStatus.fetching ||
        _moreStatus == _MoreStatus.held) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: SizedBox.square(
            dimension: 18,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: _mutedColor,
            ),
          ),
        ),
      );
    }
    if (_moreStatus == _MoreStatus.failed) {
      return Center(
        child: TextButton(
          onPressed: () => unawaited(_fetchNextPage()),
          child: Text('加载失败，点击重试', style: TextStyle(color: _textColor)),
        ),
      );
    }
    return const SizedBox.shrink();
  }
}

/// Lifecycle of the next page request; see [_onScrollNotification].
enum _MoreStatus { idle, fetching, held, failed }

/// Avatar beside the name and body; date, reply and reactions below the body.
///
const _commentGap = 16.0;
const _nameGap = 6.0;
const _activityGap = 10.0;

/// Replies load on first expansion and stay with the comment while it is shown.
class _CommentRow extends StatefulWidget {
  final BookComment comment;
  final Color textColor;
  final Color mutedColor;
  final Future<CommentReplyPage> Function(String commentId)? replyLoader;
  final Future<CommentReplyPage> Function(String commentId, String cursor)?
  loadMoreReplies;

  const _CommentRow({
    required this.comment,
    required this.textColor,
    required this.mutedColor,
    this.replyLoader,
    this.loadMoreReplies,
  });

  @override
  State<_CommentRow> createState() => _CommentRowState();
}

class _CommentRowState extends State<_CommentRow> {
  CommentReplyPage? _replies;
  bool _expanded = false;
  bool _loading = false;
  bool _failed = false;

  BookComment get comment => widget.comment;
  Color get textColor => widget.textColor;
  Color get mutedColor => widget.mutedColor;

  Future<void> _toggleReplies() async {
    if (_loading) return;
    if (_replies != null) {
      setState(() {
        _expanded = !_expanded;
        _failed = false;
      });
      return;
    }
    await _loadReplies();
  }

  Future<void> _loadReplies({String? cursor}) async {
    if (_loading) return;
    final previous = _replies;
    if (cursor == null
        ? widget.replyLoader == null
        : widget.loadMoreReplies == null) {
      return;
    }
    setState(() {
      _loading = true;
      _failed = false;
    });
    try {
      final page = await (cursor == null
          ? widget.replyLoader!(comment.id)
          : widget.loadMoreReplies!(comment.id, cursor));
      if (!mounted) return;
      setState(() {
        if (previous == null) {
          _failed = page.isEmpty;
          _replies = page.isEmpty ? null : page;
          _expanded = page.isNotEmpty;
        } else {
          final seen = previous.replies.map((reply) => reply.id).toSet();
          _replies = CommentReplyPage(
            replies: [
              ...previous.replies,
              ...page.replies.where((reply) => seen.add(reply.id)),
            ],
            totalCount: page.totalCount > 0
                ? page.totalCount
                : previous.totalCount,
            hasMore: page.hasMore && page.cursor != cursor,
            cursor: page.cursor,
          );
        }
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
    final authorStyle = TextStyle(color: mutedColor, fontSize: 14, height: 1.3);
    final bodyStyle = TextStyle(color: textColor, fontSize: 16, height: 1.5);
    final loaded = _replies;
    final replyCount = loaded != null && loaded.totalCount > 0
        ? loaded.totalCount
        : comment.replyCount;
    final canExpand = widget.replyLoader != null && replyCount > 0;
    return Padding(
      padding: const EdgeInsets.only(bottom: _commentGap),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _IdeaAvatar(
            url: comment.userAvatar,
            size: 32,
            mutedColor: mutedColor,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Flexible(
                      child: Text(
                        comment.userName.isEmpty ? '读者' : comment.userName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: authorStyle,
                      ),
                    ),
                    if (comment.isAuthor) ...[
                      const SizedBox(width: 5),
                      const Text(
                        '作者',
                        style: TextStyle(
                          color: HomePalette.accent,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: _nameGap),
                if (comment.text.isNotEmpty)
                  CommentBody(
                    comment.text,
                    emoji: comment.emoji,
                    style: bodyStyle,
                  ),
                if (comment.imageUrls.isNotEmpty) ...[
                  if (comment.text.isNotEmpty) const SizedBox(height: 8),
                  CommentImages(imageUrls: comment.imageUrls),
                ],
                const SizedBox(height: _activityGap),
                CommentActivity(
                  time: comment.paragraphTime(),
                  diggCount: comment.diggCount,
                  color: mutedColor,
                  readOnlyReplyCount: canExpand ? 0 : replyCount,
                ),
                if (_expanded && loaded != null) ...[
                  for (final reply in loaded.replies)
                    _ReplyTile(
                      reply: reply,
                      authorStyle: authorStyle,
                      bodyStyle: bodyStyle,
                      mutedColor: mutedColor,
                    ),
                  if (loaded.hasMore)
                    if (widget.loadMoreReplies != null &&
                        loaded.cursor.isNotEmpty)
                      TextButton(
                        onPressed: _loading
                            ? null
                            : () => unawaited(
                                _loadReplies(cursor: loaded.cursor),
                              ),
                        child: Text(_loading ? '加载中' : '查看更多回复'),
                      )
                    else
                      Padding(
                        padding: const EdgeInsets.only(top: 8),
                        child: Text('仅显示部分回复', style: authorStyle),
                      ),
                ],
                if (_failed) ...[
                  const SizedBox(height: 6),
                  Text(
                    '回复加载失败',
                    key: ValueKey('reader_reply_error_${comment.id}'),
                    style: TextStyle(color: mutedColor, fontSize: 12.5),
                  ),
                ],
                if (canExpand)
                  CommentReplyToggle(
                    key: ValueKey('reader_reply_toggle_${comment.id}'),
                    count: replyCount,
                    expanded: _expanded,
                    loading: _loading && !_expanded,
                    color: textColor,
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

class _ReplyTile extends StatelessWidget {
  final CommentReply reply;
  final TextStyle authorStyle;
  final TextStyle bodyStyle;
  final Color mutedColor;

  const _ReplyTile({
    required this.reply,
    required this.authorStyle,
    required this.bodyStyle,
    required this.mutedColor,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: _commentGap),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _IdeaAvatar(
            key: ValueKey('reader_reply_avatar_${reply.id}'),
            url: reply.userAvatar,
            size: 22,
            mutedColor: mutedColor,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                CommentReplyAuthor(
                  userName: reply.userName,
                  replyToUserName: reply.replyToUserName,
                  style: authorStyle,
                ),
                const SizedBox(height: _nameGap),
                if (reply.text.isNotEmpty)
                  CommentBody(reply.text, emoji: reply.emoji, style: bodyStyle),
                if (reply.imageUrls.isNotEmpty) ...[
                  if (reply.text.isNotEmpty) const SizedBox(height: 8),
                  CommentImages(imageUrls: reply.imageUrls),
                ],
                const SizedBox(height: _activityGap),
                CommentActivity(
                  time: reply.displayTime(),
                  diggCount: reply.diggCount,
                  color: mutedColor,
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Round avatar shared by paragraph comments and their replies.
class _IdeaAvatar extends StatelessWidget {
  final String url;
  final double size;
  final Color mutedColor;

  const _IdeaAvatar({
    super.key,
    required this.url,
    required this.size,
    required this.mutedColor,
  });

  Widget _fallback() => ColoredBox(
    color: mutedColor.withValues(alpha: 0.12),
    child: Icon(LucideIcons.user, size: size * 0.56, color: mutedColor),
  );

  @override
  Widget build(BuildContext context) => ClipOval(
    child: SizedBox.square(
      dimension: size,
      child: url.isEmpty
          ? _fallback()
          : Image.network(
              url,
              fit: BoxFit.cover,
              // The upstream serves 144px avatars for small slots; decode once
              // at the display size instead of keeping full-size surfaces
              // alive for every row.
              cacheWidth: (size * MediaQuery.devicePixelRatioOf(context))
                  .round(),
              gaplessPlayback: true,
              filterQuality: FilterQuality.low,
              frameBuilder: (context, child, frame, _) =>
                  frame == null ? _fallback() : child,
              errorBuilder: (context, _, _) => _fallback(),
            ),
    ),
  );
}
