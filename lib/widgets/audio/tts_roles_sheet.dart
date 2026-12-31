part of 'tts_live_control_sheet.dart';

Future<void> showTtsRolesSheet(
  BuildContext context,
  SystemTtsPlayback tts, {
  int? correctLine,
  String? pickVoice,
}) async {
  final roles = tts.roles;
  if (roles == null || tts.closed) return;
  final voices = tts.isHttpTts
      ? await tts.roleVoices()
      : [...await SystemTts.voices(engine: tts.engine), ...tts.httpVoices];
  if (!context.mounted ||
      tts.closed ||
      tts.roles != roles ||
      ModalRoute.isCurrentOf(context) == false) {
    return;
  }
  await _showTtsSheet<void>(
    context,
    (_) => _RolesSheet(
      tts: tts,
      voices: voices,
      draft: roles.draft(),
      correctLine: correctLine,
      pickVoice: pickVoice,
    ),
  );
}

class _RolesSheet extends StatefulWidget {
  const _RolesSheet({
    required this.tts,
    required this.voices,
    required this.draft,
    this.correctLine,
    this.pickVoice,
  });
  final int? correctLine;
  final String? pickVoice;
  final SystemTtsPlayback tts;
  final List<SystemTtsVoice> voices;
  final NarrationRoles draft;

  @override
  State<_RolesSheet> createState() => _RolesSheetState();
}

class _RolesSheetState extends State<_RolesSheet> {
  NarrationRoles get script => widget.draft;
  ReaderAiRequestCancellation? _request;
  bool _saving = false;
  String? _message;

  @override
  void initState() {
    super.initState();
    final line = widget.correctLine;
    final voice = widget.pickVoice;
    if (line == null && voice == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (line != null) {
        _correct(line);
      } else if (voice != null && widget.voices.isNotEmpty) {
        _pick(voice);
      }
    });
  }

  @override
  void dispose() {
    _request?.cancel();
    unawaited(widget.tts.stopRoleSample());
    super.dispose();
  }

  Future<void> _manageCast() async {
    final names = script.cast
        .where((n) => n != NarrationRoles.fallback)
        .toList();
    final selected = <String>{};
    final action = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) => HomeSheetFrame(
          title: '管理角色',
          headerAction: TextButton(
            onPressed: selected.isEmpty
                ? null
                : () => Navigator.pop(ctx, 'batch'),
            child: Text('批量配音 (${selected.length})'),
          ),
          body: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 22),
            children: [
              AudioSettingsCard(
                child: Column(
                  children: [
                    SettingsRow(
                      icon: LucideIcons.audio_lines,
                      title: '自动分配音色',
                      subtitle: '按年龄、性别标签匹配中文音色，保留已分配的角色',
                      onTap: () => Navigator.pop(ctx, 'auto'),
                    ),
                    SettingsRow(
                      icon: LucideIcons.copy,
                      title: '复制配置',
                      subtitle: '包含人名、别名及音色，不包含正文',
                      onTap: () => Navigator.pop(ctx, 'export'),
                    ),
                    SettingsRow(
                      icon: LucideIcons.clipboard,
                      title: '从剪贴板导入',
                      subtitle: '替换草稿，仅保留当前引擎可用音色',
                      onTap: () => Navigator.pop(ctx, 'import'),
                    ),
                  ],
                ),
              ),
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('点击名字编辑别名与标签，勾选角色批量配音'),
              ),
              for (final name in names)
                SettingsRow(
                  title: name,
                  subtitle: [
                    script.profiles[name] ?? '未设标签',
                    ...script.aliases.keys.where(
                      (a) => script.aliases[a] == name,
                    ),
                  ].join(' · '),
                  onTap: () => Navigator.pop(ctx, 'edit:$name'),
                  trailing: Checkbox(
                    value: selected.contains(name),
                    onChanged: (value) => update(() {
                      if (value == true) {
                        selected.add(name);
                      } else {
                        selected.remove(name);
                      }
                    }),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
    if (!mounted || action == null) return;
    try {
      if (action == 'auto') {
        final changed = script.autoAssign({
          for (final voice in widget.voices)
            if (voice.isChinese) voice.name: voice.displayLabel,
        });
        _message = changed > 0
            ? '已为 $changed 个角色配音，请检查后应用'
            : '没有匹配的音色，请设置角色标签或手动选择';
      } else if (action == 'export') {
        await Clipboard.setData(ClipboardData(text: script.exportCast()));
        _message = '已复制本书角色配置';
      } else if (action == 'import') {
        final text = (await Clipboard.getData('text/plain'))?.text;
        if (!mounted) return;
        final available = widget.voices.map((v) => v.name).toSet();
        if (text != null) {
          if (text.length > 64000) throw const FormatException();
          final raw = jsonDecode(text);
          if (raw is Map && raw['voices'] is Map) {
            for (final voice
                in (raw['voices'] as Map).values.whereType<String>()) {
              try {
                if (await widget.tts.roleVoiceAvailable(voice)) {
                  available.add(voice);
                }
              } catch (_) {}
            }
          }
        }
        script.importCast(text ?? '', available);
        _message = '已导入草稿，请检查后应用';
      } else if (action == 'batch') {
        final voice = await _chooseVoice(NarrationRoles.fallback);
        await widget.tts.stopRoleSample();
        if (!mounted || voice == null) return;
        for (final name in selected) {
          if (voice.isEmpty) {
            script.voices.remove(name);
          } else {
            script.voices[name] = voice;
          }
        }
        _message = '已修改 ${selected.length} 个角色，请检查后应用';
      } else {
        final name = action.substring(5);
        var aliases = script.aliases.keys
            .where((a) => script.aliases[a] == name)
            .join('，');
        var tag = script.profiles[name] ?? '';
        final ok = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(name),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  TextFormField(
                    initialValue: aliases,
                    maxLength: 160,
                    decoration: const InputDecoration(
                      labelText: '别名（逗号分隔）',
                      helperText: '别名将全书合并到此角色',
                    ),
                    onChanged: (v) => aliases = v,
                  ),
                  TextFormField(
                    initialValue: tag,
                    maxLength: 24,
                    decoration: const InputDecoration(
                      labelText: '音色标签',
                      hintText: '如青年女声、老年男声、童声',
                    ),
                    onChanged: (v) => tag = v,
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('确定'),
              ),
            ],
          ),
        );
        if (!mounted || ok != true) return;
        script.setIdentity(name, aliases, tag.trim());
        _message = '角色资料已更新，请检查后应用';
      }
    } catch (_) {
      _message = '操作失败，请检查配置格式或别名冲突';
    }
    if (mounted) setState(() {});
  }

  Future<String?> _pickHttpVoice(String name) async {
    final sources = widget.tts.httpSources;
    if (sources.isEmpty) return null;
    var source = sources.first;
    String? tone, emotion;
    try {
      final saved = HttpTtsVoiceBinding.decode(script.voices[name] ?? '');
      source = sources.firstWhere((s) => s.id == saved.sourceId);
      tone = source.speakers.any((s) => s.id == saved.toneId)
          ? saved.toneId
          : null;
      emotion = source.emotions.any((e) => e.id == saved.emotionTag)
          ? saved.emotionTag
          : null;
    } catch (_) {}
    String selected() => HttpTtsVoiceBinding(
      source.id,
      toneId: tone,
      emotionTag: emotion,
    ).encode();
    String? message;
    return _showTtsSheet<String>(
      context,
      (ctx) => StatefulBuilder(
        builder: (ctx, update) => HomeSheetFrame(
          title: '$name · HTTP 配音',
          body: SingleChildScrollView(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  DropdownButtonFormField<String>(
                    key: const ValueKey('http-role-source'),
                    isExpanded: true,
                    initialValue: source.id,
                    decoration: const InputDecoration(labelText: '音源'),
                    items: [
                      for (final s in sources)
                        DropdownMenuItem(value: s.id, child: Text(s.name)),
                    ],
                    onChanged: (id) => update(() {
                      source = sources.firstWhere((s) => s.id == id);
                      tone = null;
                      emotion = null;
                      message = null;
                    }),
                  ),
                  DropdownButtonFormField<String>(
                    key: ValueKey('http-role-tone-${source.id}'),
                    isExpanded: true,
                    initialValue: tone ?? '',
                    decoration: const InputDecoration(labelText: '音色'),
                    items: [
                      const DropdownMenuItem(value: '', child: Text('默认音色')),
                      for (final s in source.speakers)
                        DropdownMenuItem(value: s.id, child: Text(s.label)),
                    ],
                    onChanged: (id) =>
                        update(() => tone = id == '' ? null : id),
                  ),
                  DropdownButtonFormField<String>(
                    key: ValueKey('http-role-emotion-${source.id}'),
                    isExpanded: true,
                    initialValue: emotion ?? '',
                    decoration: const InputDecoration(labelText: '情绪'),
                    items: [
                      const DropdownMenuItem(value: '', child: Text('默认情绪')),
                      for (final e in source.emotions)
                        DropdownMenuItem(value: e.id, child: Text(e.label)),
                    ],
                    onChanged: (id) =>
                        update(() => emotion = id == '' ? null : id),
                  ),
                  if (message != null) Text(message!),
                  Wrap(
                    spacing: 8,
                    children: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, ''),
                        child: Text(NarrationRoles.inheritLabel(name)),
                      ),
                      TextButton(
                        onPressed: () async {
                          try {
                            await widget.tts.sampleRole(selected());
                          } catch (_) {
                            if (ctx.mounted) {
                              update(() => message = '试听失败，请检查音源与音色');
                            }
                          }
                        },
                        child: const Text('试听'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.pop(ctx, selected()),
                        child: const Text('确定'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _sampleVoice(String voice) async {
    try {
      await widget.tts.sampleRole(voice);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('试听失败，请检查语音引擎和音色')));
      }
    }
  }

  Future<String?> _chooseVoice(String name) async {
    if (widget.tts.httpSources.isEmpty && !widget.tts.isHttpTts) {
      return showSystemTtsVoiceSheet(
        context,
        voices: widget.voices,
        selectedVoice: script.voices[name],
        inheritLabel: NarrationRoles.inheritLabel(name),
        onSample: _sampleVoice,
      );
    }
    final backend = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: Text('$name · 选择音源'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, 'system'),
            child: const Text('系统 TTS'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, 'http'),
            child: const Text('HTTP 朗读'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, 'inherit'),
            child: Text(NarrationRoles.inheritLabel(name)),
          ),
        ],
      ),
    );
    if (!mounted || backend == null) return null;
    if (backend == 'inherit') return '';
    if (backend == 'http') return _pickHttpVoice(name);
    final engines = await SystemTts.engines();
    if (!mounted) return null;
    final engine = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('选择系统引擎'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, ''),
            child: const Text('系统默认引擎'),
          ),
          for (final e in engines.engines)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, e.package),
              child: Text(e.label),
            ),
        ],
      ),
    );
    if (!mounted || engine == null) return null;
    final selectedEngine = engine.isEmpty
        ? (await SystemTtsPreferences.load()).engine ?? engines.defaultEngine
        : engine;
    final native = await SystemTts.voices(engine: selectedEngine);
    if (!mounted) return null;
    final refs = [
      SystemTtsVoice(
        name: SystemTtsVoiceBinding(engine: selectedEngine).encode(),
        locale: 'zh',
        label: '系统默认音色',
        network: false,
      ),
      for (final v in native)
        SystemTtsVoice(
          name: SystemTtsVoiceBinding(
            engine: selectedEngine,
            voice: v.name,
          ).encode(),
          locale: v.locale,
          label: v.displayLabel,
          network: v.network,
        ),
    ];
    return showSystemTtsVoiceSheet(
      context,
      voices: refs,
      selectedVoice: script.voices[name],
      inheritLabel: NarrationRoles.inheritLabel(name),
      onSample: _sampleVoice,
    );
  }

  Future<void> _pick(String name) async {
    String? choice;
    try {
      choice = await _chooseVoice(name);
    } catch (_) {
      if (mounted) setState(() => _message = '无法加载音源，请检查系统引擎');
      return;
    }
    await widget.tts.stopRoleSample();
    if (!mounted || choice == null) return;
    final selected = choice;
    setState(() {
      if (selected.isEmpty) {
        script.voices.remove(name);
      } else {
        script.voices[name] = selected;
      }
    });
  }

  Future<void> _correct(int i) async {
    var name = script.speaker(i);
    final related = script.relatedLines(i);
    var batch = false;
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('修改说话人'),
        scrollable: true,
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextFormField(
              initialValue: name,
              autofocus: true,
              maxLength: NarrationRoles.nameLimit,
              decoration: const InputDecoration(
                labelText: '角色名',
                helperText: '填“旁白”使用本书旁白音色',
              ),
              onChanged: (value) => name = value.trim(),
            ),
            if (related.length > 1)
              StatefulBuilder(
                builder: (context, update) => CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  activeColor: HomePalette.of(context).accentText,
                  value: batch,
                  title: Text('一起修改本章同角色的 ${related.length} 句'),
                  subtitle: const Text('保留其他手动修改'),
                  onChanged: (value) => update(() => batch = value == true),
                ),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, ''),
            child: const Text('恢复自动'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, name),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (!mounted || result == null) return;
    setState(() {
      if (result.isEmpty) {
        script.manual.remove(i);
      } else {
        for (final index in batch ? related : [i]) {
          script.manual[index] = result;
        }
      }
    });
  }

  Future<void> _identify() async {
    final contexts = script.contexts;
    if (contexts.isEmpty) {
      setState(() => _message = '没有待识别的对话');
      return;
    }
    final confirmed = await confirmArchiveAction(
      context,
      title: '用 AI 识别说话人？',
      message:
          '将本章 ${contexts.length} 句对话、附近短句和本书角色名及别名发送到“人物卡提取”已配置的服务商，可能产生费用。手动修改的句子会保留。',
      destructive: false,
      confirmLabel: '发送并识别',
    );
    if (!confirmed || !mounted) return;
    final request = ReaderAiRequestCancellation();
    setState(() {
      _request = request;
      _message = null;
    });
    try {
      final names = await ReaderAiFeaturesStore.instance.identifySpeakers(
        bookId: script.bookId,
        chapterId: script.chapterId,
        contexts: contexts,
        knownNames: script.speakerHints,
        cancellation: request,
      );
      if (!mounted || request.isCancelled) return;
      script.inferred.addAll(names);
      _message = '识别了 ${names.length} 句，请检查后应用';
    } on AiNetworkException catch (e) {
      _message = e.message;
    } catch (_) {
      _message = '识别失败，可继续手动分配角色';
    } finally {
      if (mounted) setState(() => _request = null);
    }
  }

  Future<void> _save() async {
    setState(() => _saving = true);
    try {
      await widget.tts.applyRoles(script);
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _message = '未能应用，请检查当前章节并重试';
        });
      }
    }
  }

  void _setEnabled(bool enabled) => setState(() => script.enabled = enabled);

  Widget _voiceSettings(HomePalette palette, bool busy) {
    final names = [NarrationRoles.narrator, ...script.cast];
    final canPick = !busy && widget.voices.isNotEmpty;
    return SettingsPresentation(
      child: AudioSettingsCard(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            SettingsRow(
              icon: LucideIcons.users,
              title: '本书启用',
              subtitle: '角色音色全书通用。未设置旁白时沿用朗读音色，未分配的角色使用默认对话音色。',
              enabled: !busy,
              onTap: busy ? null : () => _setEnabled(!script.enabled),
              trailing: SettingsSwitch(
                semanticLabel: '本书启用',
                value: script.enabled,
                onChanged: busy ? null : _setEnabled,
              ),
            ),
            if (script.enabled) ...[
              SettingsRow(
                icon: LucideIcons.users,
                title: '管理角色',
                subtitle: '别名、自动配音、批量修改与配置迁移',
                onTap: busy ? null : _manageCast,
              ),
              if (widget.tts.supportsDelivery)
                SettingsRow(
                  icon: LucideIcons.sliders_horizontal,
                  title: '角色语气与音量',
                  subtitle: '按人物调整语速、音调和音量',
                  onTap: busy
                      ? null
                      : () => _showTtsSheet<void>(
                          context,
                          (_) => _DeliverySheet(script, widget.tts),
                        ),
                ),
              if (widget.voices.isEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
                  child: Text(
                    '引擎没有提供可选音色，请先切换支持多个音色的引擎。',
                    style: TextStyle(color: palette.muted),
                  ),
                ),
              for (final name in names) ...[
                Divider(
                  height: 1,
                  indent: 48,
                  endIndent: 16,
                  color: palette.line.withValues(
                    alpha: palette.eink ? .9 : .55,
                  ),
                ),
                SettingsRow(
                  icon: name == NarrationRoles.fallback
                      ? LucideIcons.audio_lines
                      : LucideIcons.user,
                  title: name == NarrationRoles.fallback ? '默认对话' : name,
                  subtitle:
                      script.voices[name] != null &&
                          (HttpTtsVoiceBinding.isEncoded(script.voices[name]) ||
                              SystemTtsVoiceBinding.isEncoded(
                                script.voices[name],
                              ))
                      ? widget.tts.roleVoiceLabel(script.voices[name])
                      : widget.voices
                                .where((v) => v.name == script.voices[name])
                                .firstOrNull
                                ?.displayLabel ??
                            NarrationRoles.inheritLabel(name),
                  enabled: canPick,
                  onTap: canPick ? () => _pick(name) : null,
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _dialogueHeader(HomePalette palette, bool busy) => Padding(
    padding: const EdgeInsets.only(top: 8, left: 4),
    child: Wrap(
      alignment: WrapAlignment.spaceBetween,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Text(
          '本章对话 · ${script.lines.length}',
          style: TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w600,
            color: palette.ink,
          ),
        ),
        TextButton.icon(
          style: TextButton.styleFrom(foregroundColor: palette.accentText),
          onPressed: busy || script.lines.isEmpty ? null : _identify,
          icon: const Icon(LucideIcons.sparkles, size: 16),
          label: Text(_request == null ? 'AI 识别说话人' : '识别中…'),
        ),
      ],
    ),
  );

  Widget _dialogue(int i, HomePalette palette, bool busy) {
    final line = script.lines[i];
    final typography = Theme.of(context).textTheme;
    final source = script.manual.containsKey(i)
        ? ' · 手动'
        : script.inferred.containsKey(i)
        ? ' · AI'
        : '';
    return Column(
      children: [
        if (i > 0) Divider(height: 1, color: palette.line),
        ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 4),
          titleTextStyle: typography.bodyLarge?.copyWith(
            fontSize: 15,
            height: 1.4,
            color: palette.ink,
          ),
          subtitleTextStyle: typography.bodyMedium?.copyWith(
            fontSize: 13,
            color: palette.muted,
          ),
          title: Text(
            script.text.substring(line.start, line.end),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
          subtitle: Text('${script.speaker(i)}$source'),
          trailing: Icon(LucideIcons.pencil, size: 16, color: palette.muted),
          onTap: busy ? null : () => _correct(i),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final palette = HomePalette.of(context);
    final busy = _request != null || _saving;
    return HomeSheetFrame(
      title: '多角色朗读',
      headerAction: TextButton(
        style: TextButton.styleFrom(foregroundColor: palette.accentText),
        onPressed: busy ? null : _save,
        child: const Text('应用'),
      ),
      body: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_message != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
              child: Text(
                _message!,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: palette.accentText),
              ),
            ),
          Flexible(
            child: ListView.builder(
              shrinkWrap: true,
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 20),
              itemCount: script.enabled ? script.lines.length + 1 : 1,
              itemBuilder: (context, index) {
                if (index > 0) return _dialogue(index - 1, palette, busy);
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _voiceSettings(palette, busy),
                    if (script.enabled) ...[
                      _dialogueHeader(palette, busy),
                      if (script.lines.isEmpty)
                        Text(
                          '本章未找到带引号的对话',
                          style: TextStyle(color: palette.muted),
                        ),
                    ],
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
