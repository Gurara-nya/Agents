import 'models.dart';

/// 演示数据：沿用 DESIGN.md 里“给文件同步工具设计重试机制”的那次讨论。

class Seed {
  Seed() : base = DateTime.now().subtract(const Duration(minutes: 42));

  final DateTime base;
  DateTime at(int minutes, [int seconds = 0]) => base.add(Duration(minutes: minutes, seconds: seconds));

  List<Member> members() => const [
        Member(
          id: 'astra',
          name: 'Astra',
          vendor: Vendor.openai,
          model: 'gpt-6.2-astra',
          builtin: true,
          modelVerified: true,
          status: MemberStatus.idle,
        ),
        Member(
          id: 'sol',
          name: 'Sol',
          vendor: Vendor.openai,
          model: 'gpt-6.2-sol',
          builtin: true,
          modelVerified: true,
          status: MemberStatus.awaitingApproval,
          activity: '等待批准：pytest -q tests/test_retry.py',
        ),
        Member(
          id: 'carbon',
          name: 'Carbon',
          vendor: Vendor.google,
          model: 'gemini-4-carbon',
          builtin: true,
          modelVerified: true,
          status: MemberStatus.idle,
        ),
      ];

  List<Project> projects() => [
        Project(
          id: 'p-sync',
          name: 'file-sync',
          path: r'D:\work\file-sync',
          git: GitState(
            branch: 'feat/retry-ledger',
            dirtyCount: 3,
            lastCommit: 'a1c9f0e',
            updatedAt: at(31),
          ),
          rooms: [
            Room(
              id: 'r-retry',
              projectId: 'p-sync',
              name: '重试机制设计',
              memberIds: const ['astra', 'carbon', 'sol'],
              sessions: const {
                'astra': 'thr_01JD7F3A9QK2',
                'carbon': '6f1c2b7e-41aa-4c3e-9b1d-77e2c41b0d55',
                'sol': 'thr_01JD9C2E5MWX',
              },
              lastPreview: 'Sol：提交两个测试用例和预期结果，请你审阅。',
              lastAt: at(31),
            ),
            Room(
              id: 'r-resume',
              projectId: 'p-sync',
              name: '断点续传评审',
              memberIds: const ['astra', 'carbon'],
              sessions: const {'astra': 'thr_01JDA41BV7TR', 'carbon': '0b9e2d64-5c1f-4f0a-a1e8-3f6c90d2e7b1'},
              unread: 2,
              lastPreview: 'Carbon：分块校验建议改成 xxhash3。',
              lastAt: at(12),
            ),
            Room(
              id: 'r-release',
              projectId: 'p-sync',
              name: '发布检查清单',
              memberIds: const ['sol'],
              sessions: const {'sol': 'thr_01JD5Z0Q1HNE'},
              lastPreview: 'Sol：清单已按发布顺序排好。',
              lastAt: at(-180),
            ),
          ],
        ),
        Project(
          id: 'p-bench',
          name: 'agents-workbench',
          path: r'D:\work\agents-workbench',
          git: GitState(
            branch: 'main',
            dirtyCount: 1,
            lastCommit: '4e2b81d',
            updatedAt: at(-60),
          ),
          rooms: [
            Room(
              id: 'r-bridge',
              projectId: 'p-bench',
              name: '接入层联调',
              memberIds: const ['astra', 'sol', 'carbon'],
              sessions: const {
                'astra': 'thr_01JD2K8S0DPA',
                'sol': 'thr_01JD2K8SDQ3M',
                'carbon': 'a41d7c09-2e6b-47d5-8f2a-c1e95b0d36aa',
              },
              unread: 1,
              lastPreview: 'Carbon：已从默认 Neon 切到 Carbon 并核对。',
              lastAt: at(-60),
            ),
          ],
        ),
      ];

  Map<String, List<Message>> messages() => {
        'r-retry': _retry(),
        'r-resume': _resume(),
        'r-release': _release(),
        'r-bridge': _bridge(),
      };

  Message _event(String room, String id, DateTime t, String text, [Json meta = const {}]) => Message(
        id: id,
        roomId: room,
        authorId: systemId,
        createdAt: t,
        kind: MessageKind.event,
        body: text,
        meta: meta,
      );

  List<Message> _retry() {
    const r = 'r-retry';
    return [
      Message(
        id: 'm1',
        roomId: r,
        authorId: userId,
        to: const ['astra'],
        createdAt: at(0),
        body: '先拟重试方案，请 Carbon 用断网场景复核，最后由 Sol 整理测试。',
        deliveries: const {'astra': DeliveryState.done},
        meta: const {'mode': 'relay'},
      ),
      _event(r, 'e1', at(0, 2), '接力开始 · 起点 Astra · 交接上限 8', const {'type': 'relay.start'}),
      Message(
        id: 'm2',
        roomId: r,
        authorId: 'astra',
        to: const ['carbon'],
        replyToId: 'm1',
        createdAt: at(1),
        thinkingSeconds: 9,
        thoughts: '目标是保证至少送达一次，同时不能重复写入。现有实现超时就重发，没有幂等保护。先给出最小方案，再请 Carbon 从断网角度挑战。',
        toolCalls: const [
          ToolCall(id: 't1', title: '读取 src/sync/retry.py', kind: ToolKind.read, status: ToolStatus.done),
          ToolCall(id: 't2', title: '搜索 send_with_retry 的调用方', kind: ToolKind.search, status: ToolStatus.done, detail: '找到 3 处'),
        ],
        body: '我准备在**未收到回执时重发**。初步方案：\n\n'
            '1. 每次写入前生成请求编号 `request_id`\n'
            '2. 超时后按指数退避重发，最多 5 次，单次等待上限 30 秒\n'
            '3. 重发前暂不做任何查询\n\n'
            '请检查“对方已经写入、回执刚好丢失”的情况。',
        deliveries: const {'carbon': DeliveryState.done},
      ),
      _event(r, 'e2', at(2), 'Astra 把接力交给 Carbon · 交接 1/8',
          const {'type': 'handoff', 'from': 'astra', 'to': 'carbon', 'n': 1, 'limit': 8}),
      Message(
        id: 'm3',
        roomId: r,
        authorId: 'carbon',
        to: const ['astra'],
        replyToId: 'm2',
        createdAt: at(6),
        thinkingSeconds: 14,
        thoughts: '模拟了 50 轮丢回执：方案 3 会在 11 轮里产生重复写入。根因是重发前没有核对服务端状态。',
        toolCalls: const [
          ToolCall(id: 't3', title: '读取 src/sync/transport.py', kind: ToolKind.read, status: ToolStatus.done),
          ToolCall(
            id: 't4',
            title: '运行断网模拟',
            kind: ToolKind.execute,
            status: ToolStatus.done,
            detail: 'python -m sync.sim --drop-ack --rounds 50',
          ),
        ],
        body: '这时重发可能导致**重复写入**：50 轮模拟里有 11 轮写了两次。\n\n'
            '建议把请求编号和写入结果一起持久化，重连后先查这个编号：\n\n'
            '```python\n'
            'existing = await client.lookup(request_id)\n'
            'if existing is not None:\n'
            '    return existing\n'
            '```\n\n'
            '另外 `TimeoutError` 和 `ConnectionError` 要分开记录，便于事后核对。',
        deliveries: const {'astra': DeliveryState.done},
      ),
      _event(r, 'e3', at(7), 'Carbon 把接力交回 Astra · 交接 2/8',
          const {'type': 'handoff', 'from': 'carbon', 'to': 'astra', 'n': 2, 'limit': 8}),
      Message(
        id: 'm4',
        roomId: r,
        authorId: 'astra',
        to: const ['sol'],
        replyToId: 'm3',
        createdAt: at(12),
        thinkingSeconds: 6,
        thoughts: 'Carbon 的反例成立。改为：写入前登记请求编号，异常后先查询，再决定是否重发。',
        toolCalls: const [
          ToolCall(id: 't5', title: '修改 src/sync/retry.py', kind: ToolKind.edit, status: ToolStatus.done, detail: '+18 −5'),
          ToolCall(id: 't6', title: '新建 src/sync/ledger.py', kind: ToolKind.edit, status: ToolStatus.done, detail: '+22'),
        ],
        artifactIds: const ['a-patch', 'a-ledger'],
        body: '采纳。已按 Carbon 的建议改写 `send_with_retry`，并补上写入台账 `WriteLedger`。\n\n'
            '请按刚才两条消息整理“写入前断网”和“写入后丢回执”两个测试。',
        deliveries: const {'sol': DeliveryState.done},
      ),
      _event(r, 'e4', at(13), 'Astra 把接力交给 Sol · 交接 3/8',
          const {'type': 'handoff', 'from': 'astra', 'to': 'sol', 'n': 3, 'limit': 8}),
      Message(
        id: 'm5',
        roomId: r,
        authorId: 'sol',
        replyToId: 'm4',
        createdAt: at(31),
        thinkingSeconds: 11,
        thoughts: '两个场景的区别在于服务端是否已经落盘。用一个可注入故障的假客户端分别模拟。',
        toolCalls: const [
          ToolCall(id: 't7', title: '新建 tests/test_retry.py', kind: ToolKind.edit, status: ToolStatus.done, detail: '+24'),
          ToolCall(
            id: 'tc-sol-pytest',
            title: '运行测试',
            kind: ToolKind.execute,
            status: ToolStatus.pending,
            detail: 'pytest -q tests/test_retry.py',
          ),
        ],
        artifactIds: const ['a-tests'],
        body: '提交两个测试用例和预期结果，请你审阅。\n\n'
            '- `test_disconnect_before_write`：写入前断网 → 重发一次，服务端只有 1 条记录\n'
            '- `test_ack_lost_after_write`：写入后丢回执 → 重连先查编号，不再重发\n\n'
            '运行测试需要你批准一次命令执行。',
      ),
      _event(r, 'e5', at(31, 20), 'Sol 把结果交回给你 · 交接 4/8 · 等你审阅',
          const {'type': 'handoff', 'from': 'sol', 'to': 'user', 'n': 4, 'limit': 8}),
    ];
  }

  List<Message> _resume() {
    const r = 'r-resume';
    return [
      Message(
        id: 'rs1',
        roomId: r,
        authorId: userId,
        to: const ['carbon', 'astra'],
        createdAt: at(4),
        body: '看一下断点续传的分块校验，现在用的 md5 太慢了。',
        deliveries: const {'carbon': DeliveryState.done, 'astra': DeliveryState.done},
        meta: const {'mode': 'fanout'},
      ),
      Message(
        id: 'rs2',
        roomId: r,
        authorId: 'carbon',
        to: const [userId],
        replyToId: 'rs1',
        createdAt: at(9),
        thinkingSeconds: 7,
        body: '分块校验建议改成 **xxhash3**：\n\n'
            '- 校验只用于发现传输损坏，不需要密码学强度\n'
            '- 本机实测 64 MB 分块，md5 约 160 ms，xxh3 约 9 ms\n\n'
            '服务端旧数据保留 md5 字段，迁移期两种都认。',
      ),
      Message(
        id: 'rs3',
        roomId: r,
        authorId: 'astra',
        to: const [userId],
        replyToId: 'rs1',
        createdAt: at(12),
        thinkingSeconds: 5,
        body: '同意 Carbon。补充一点：分块大小可以按网络状况在 8–64 MB 之间自适应，弱网下重传代价更小。',
      ),
    ];
  }

  List<Message> _release() {
    const r = 'r-release';
    return [
      Message(
        id: 'rl1',
        roomId: r,
        authorId: userId,
        to: const ['sol'],
        createdAt: at(-200),
        body: '整理一份 0.4 版本的发布检查清单。',
        deliveries: const {'sol': DeliveryState.done},
        meta: const {'mode': 'direct'},
      ),
      Message(
        id: 'rl2',
        roomId: r,
        authorId: 'sol',
        to: const [userId],
        replyToId: 'rl1',
        createdAt: at(-180),
        body: '清单已按发布顺序排好：\n\n'
            '- [x] 更新 CHANGELOG 与版本号\n'
            '- [x] 全量测试通过（Windows / macOS）\n'
            '- [ ] 断网回归：重试与断点续传\n'
            '- [ ] 打包签名并上传\n'
            '- [ ] 发布说明',
      ),
    ];
  }

  List<Message> _bridge() {
    const r = 'r-bridge';
    return [
      Message(
        id: 'b1',
        roomId: r,
        authorId: userId,
        createdAt: at(-75),
        body: '今晚把 Codex 和 agy 两端的握手再跑一遍，结果各自发到群里。',
        meta: const {'mode': 'group'},
      ),
      Message(
        id: 'b2',
        roomId: r,
        authorId: 'astra',
        to: const [userId],
        replyToId: 'b1',
        createdAt: at(-68),
        body: 'Codex CLI `0.171.0-alpha.13.2` 握手正常，App Server 返回的模型目录包含 Astra 和 Sol。',
      ),
      Message(
        id: 'b3',
        roomId: r,
        authorId: 'carbon',
        to: const [userId],
        replyToId: 'b1',
        createdAt: at(-60),
        body: '`Antigravity ACP Server 1.5.18`，协议版本 1，支持会话载入和恢复。'
            '已从默认 Neon 切到 Carbon 并核对服务端返回的当前值。',
      ),
    ];
  }

  TaskInfo retryTask() => TaskInfo(
        id: 'task-retry',
        roomId: 'r-retry',
        goal: '给文件同步工具设计重试机制',
        ownerId: 'astra',
        participantIds: const ['astra', 'carbon', 'sol'],
        handoffs: 4,
        handoffLimit: 8,
        status: RelayStatus.awaitingUser,
        holderId: userId,
        criteria: const [
          Criterion('方案覆盖“回执丢失”', done: true),
          Criterion('Carbon 用断网场景复核', done: true),
          Criterion('Sol 提交测试并由你审阅'),
        ],
        chain: [
          Handoff(from: userId, to: 'astra', at: at(0), messageId: 'm1', note: '拟重试方案'),
          Handoff(from: 'astra', to: 'carbon', at: at(2), messageId: 'm2', note: '断网场景复核'),
          Handoff(from: 'carbon', to: 'astra', at: at(7), messageId: 'm3', note: '请求编号持久化'),
          Handoff(from: 'astra', to: 'sol', at: at(13), messageId: 'm4', note: '整理两个测试'),
          Handoff(from: 'sol', to: userId, at: at(31, 20), messageId: 'm5', note: '等你审阅'),
        ],
      );

  List<Artifact> retryArtifacts() => [
        _artifact('a-patch', ArtifactKind.patch, 'src/sync/retry.py', 'astra', at(12), 2, '按请求编号去重的重试', _retryDiff),
        _artifact('a-ledger', ArtifactKind.patch, 'src/sync/ledger.py', 'astra', at(12), 1, '新增写入台账', _ledgerDiff),
        _artifact('a-tests', ArtifactKind.tests, 'tests/test_retry.py', 'sol', at(31), 1, '2 个用例 · 待运行', _testsDiff,
            status: '待审阅'),
      ];

  Artifact _artifact(String id, ArtifactKind kind, String path, String author, DateTime t, int v, String summary,
      String diff,
      {String? status}) {
    var add = 0, del = 0;
    for (final line in diff.split('\n')) {
      if (line.startsWith('+++') || line.startsWith('---')) continue;
      if (line.startsWith('+')) add++;
      if (line.startsWith('-')) del++;
    }
    return Artifact(
      id: id,
      roomId: 'r-retry',
      kind: kind,
      title: path,
      path: path,
      authorId: author,
      createdAt: t,
      version: v,
      summary: summary,
      diff: diff,
      additions: add,
      deletions: del,
      status: status,
    );
  }

  ApprovalRequest seedApproval() => ApprovalRequest(
        id: 'ap-sol-pytest',
        roomId: 'r-retry',
        memberId: 'sol',
        action: '执行命令',
        detail: 'pytest -q tests/test_retry.py',
        cwd: r'D:\work\file-sync',
        reason: '运行刚提交的两个测试',
        createdAt: at(31, 10),
        turnKey: 'm5',
        risk: const ['command'],
        suggestedRule: const ApprovalRule(
          id: '',
          match: 'commandPrefix',
          decision: 'allow',
          prefix: ['pytest', '-q'],
        ),
        options: standardOptions(prefix: const ['pytest', '-q']),
      );

  Map<String, List<QuestionRequest>> questions() => {
        'r-resume': [
          QuestionRequest(
            id: 'q-resume-chunk',
            roomId: 'r-resume',
            memberId: 'carbon',
            turnKey: 'rs2',
            createdAt: DateTime.now(),
            autoResolutionMs: 180000,
            questions: const [
              QuestionField(
                id: 'hash_migration',
                header: '校验迁移策略',
                question: '旧数据仍带有 md5 摘要，上线 xxhash3 时你希望怎么兼容？',
                options: [
                  QuestionOption(label: '双字段并行读取，新块全写 xxhash3', description: '零停机迁移，回滚安全'),
                  QuestionOption(label: '后台离线回填 xxhash3 后切主', description: '统一格式，略占磁盘 IO'),
                ],
                isOther: true,
              ),
              QuestionField(
                id: 'min_chunk_mb',
                header: '弱网最小分块',
                question: '自适应分块的下限设为多少 MB？',
                type: 'number',
                required: false,
              ),
            ],
          ),
        ],
      };

  Map<String, BoardSnapshot> boards(List<Project> ps) {
    final gitByProj = {for (final p in ps) p.id: p.git};
    return {
      'r-retry': BoardSnapshot(
        roomId: 'r-retry',
        projectId: 'p-sync',
        goal: '给文件同步工具设计幂等重试机制',
        focusItemId: 'bi-tests',
        git: gitByProj['p-sync']!,
        updatedAt: at(31, 20),
        version: 6,
        items: [
          BoardItem(
            id: 'bi-tests',
            roomId: 'r-retry',
            title: '补齐双场景单测并执行回归',
            status: BoardItemStatus.review,
            ownerId: 'sol',
            summary: '已提交写入前断网与丢回执 2 个用例，等待批准执行 pytest',
            priority: 3,
            artifactIds: const ['a-tests'],
            updatedBy: 'sol',
            updatedAt: at(31),
            version: 2,
          ),
          BoardItem(
            id: 'bi-ledger',
            roomId: 'r-retry',
            title: '落地 WriteLedger 与 request_id 查询去重',
            status: BoardItemStatus.done,
            ownerId: 'astra',
            summary: '已改写 send_with_retry 并落盘 WriteLedger 台账',
            priority: 2,
            artifactIds: const ['a-patch', 'a-ledger'],
            updatedBy: 'astra',
            updatedAt: at(12),
            version: 3,
          ),
          BoardItem(
            id: 'bi-sim',
            roomId: 'r-retry',
            title: '断网与丢回执 50 轮故障注入复核',
            status: BoardItemStatus.done,
            ownerId: 'carbon',
            summary: '验证出旧方案 11/50 轮重复写入，推动改用先查编号策略',
            priority: 2,
            updatedBy: 'carbon',
            updatedAt: at(6),
            version: 2,
          ),
          BoardItem(
            id: 'bi-timeout',
            roomId: 'r-retry',
            title: '连续超时 30s 退避上限压测',
            status: BoardItemStatus.todo,
            ownerId: 'sol',
            summary: '等本轮双场景审阅通过后补测',
            priority: 1,
            updatedBy: 'astra',
            updatedAt: at(13),
            version: 1,
          ),
        ],
      ),
      'r-resume': BoardSnapshot(
        roomId: 'r-resume',
        projectId: 'p-sync',
        goal: '评审断点续传分块校验与弱网自适应分块',
        focusItemId: 'bi-xxh3',
        git: gitByProj['p-sync']!,
        updatedAt: at(12),
        version: 3,
        items: [
          BoardItem(
            id: 'bi-xxh3',
            roomId: 'r-resume',
            title: '分块校验从 md5 迁移至 xxhash3（双兼容）',
            status: BoardItemStatus.doing,
            ownerId: 'carbon',
            summary: '64 MB 分块耗时从 160 ms 降至 9 ms，旧数据保留 md5 兼容字段',
            priority: 2,
            updatedBy: 'carbon',
            updatedAt: at(9),
            version: 2,
          ),
          BoardItem(
            id: 'bi-chunk',
            roomId: 'r-resume',
            title: '8–64 MB 自适应分块策略设计',
            status: BoardItemStatus.todo,
            ownerId: 'astra',
            summary: '按弱网重传率动态下调分块大小',
            priority: 1,
            updatedBy: 'astra',
            updatedAt: at(12),
            version: 1,
          ),
        ],
      ),
      'r-release': BoardSnapshot(
        roomId: 'r-release',
        projectId: 'p-sync',
        goal: 'v0.4 发布检查清单收敛',
        git: gitByProj['p-sync']!,
        updatedAt: at(-180),
        version: 2,
        items: [
          BoardItem(
            id: 'bi-rel-1',
            roomId: 'r-release',
            title: '断网回归：重试与断点续传联测',
            status: BoardItemStatus.blocked,
            ownerId: 'sol',
            summary: '依赖「重试机制设计」圆桌的测试审阅完成',
            priority: 2,
            updatedBy: 'sol',
            updatedAt: at(-180),
            version: 1,
          ),
        ],
      ),
      'r-bridge': BoardSnapshot(
        roomId: 'r-bridge',
        projectId: 'p-bench',
        goal: 'Codex App Server 与 Google agy acp 握手联调',
        git: gitByProj['p-bench']!,
        updatedAt: at(-60),
        version: 2,
        items: [
          BoardItem(
            id: 'bi-acp',
            roomId: 'r-bridge',
            title: '确认 agy acp 显式切换 Carbon 并校验返回值',
            status: BoardItemStatus.done,
            ownerId: 'carbon',
            summary: '已从默认 Neon 切至 gemini-4-carbon，协议版本 1 握手正常',
            priority: 2,
            updatedBy: 'carbon',
            updatedAt: at(-60),
            version: 1,
          ),
        ],
      ),
    };
  }

  Map<String, List<MinuteEntry>> minutes() => {
        'r-retry': [
          MinuteEntry(
            id: 'min-1u',
            roomId: 'r-retry',
            seq: 1,
            milestoneId: 'ms-1',
            alignedAt: at(0),
            track: MinuteTrack.user,
            kind: MinuteKind.decision,
            authorId: userId,
            title: '圆桌开题：确定重试机制分工链路',
            bullets: const ['Astra 起草重试方案 → Carbon 断网复核 → Sol 补测试'],
            refMessageIds: const ['m1'],
            gitRef: 'a1c9f0e',
            createdAt: at(0),
          ),
          MinuteEntry(
            id: 'min-1s',
            roomId: 'r-retry',
            seq: 2,
            milestoneId: 'ms-1',
            alignedAt: at(0),
            track: MinuteTrack.scribe,
            kind: MinuteKind.decision,
            authorId: scribeId,
            title: '开题建档 · 分支 feat/retry-ledger',
            bullets: const [
              '目标：给文件同步工具设计幂等重试机制；参会：Astra / Carbon / Sol',
              '已开启双轨纪要并绑定共享 Git 仓库（交接上限 8 次）',
            ],
            refMessageIds: const ['m1'],
            gitRef: 'a1c9f0e',
            createdAt: at(0, 2),
          ),
          MinuteEntry(
            id: 'min-2p',
            roomId: 'r-retry',
            seq: 3,
            milestoneId: 'ms-2',
            alignedAt: at(2),
            track: MinuteTrack.participant,
            kind: MinuteKind.handoff,
            authorId: 'astra',
            title: '初版方案完成，移交 Carbon 复核丢回执',
            bullets: const [
              '提出 request_id + 指数退避（最多 5 次、单次上限 30s）',
              '明确请求 Carbon 针对“已写入但回执丢失”做反例验证',
            ],
            refMessageIds: const ['m2'],
            boardItemId: 'bi-sim',
            gitRef: 'a1c9f0e',
            createdAt: at(2),
          ),
          MinuteEntry(
            id: 'min-2s',
            roomId: 'r-retry',
            seq: 4,
            milestoneId: 'ms-2',
            alignedAt: at(2),
            track: MinuteTrack.scribe,
            kind: MinuteKind.handoff,
            authorId: scribeId,
            title: '交接 #1 对齐：Astra → Carbon（潜在幂等风险）',
            bullets: const [
              'Astra 方案第 3 条“重发前不做查询”存在重复写入风险，待故障注入实测',
              '桌面卡片「断网与丢回执 50 轮故障注入复核」已指派给 Carbon',
            ],
            refMessageIds: const ['m2'],
            boardItemId: 'bi-sim',
            gitRef: 'a1c9f0e',
            createdAt: at(2, 2),
          ),
          MinuteEntry(
            id: 'min-3p',
            roomId: 'r-retry',
            seq: 5,
            milestoneId: 'ms-3',
            alignedAt: at(12),
            track: MinuteTrack.participant,
            kind: MinuteKind.artifact,
            authorId: 'astra',
            title: '采纳 Carbon 反例并落盘 WriteLedger，交由 Sol 写测试',
            bullets: const [
              'Carbon 50 轮模拟命中 11 次重复写入；改用重连先查 request_id 台账',
              '已修改 src/sync/retry.py（+18 −5）并新增 src/sync/ledger.py（+22）',
            ],
            refMessageIds: const ['m3', 'm4'],
            boardItemId: 'bi-ledger',
            gitRef: 'a1c9f0e',
            createdAt: at(12),
          ),
          MinuteEntry(
            id: 'min-3s',
            roomId: 'r-retry',
            seq: 6,
            milestoneId: 'ms-3',
            alignedAt: at(12),
            track: MinuteTrack.scribe,
            kind: MinuteKind.artifact,
            authorId: scribeId,
            title: '共识落地对齐：幂等台账方案定稿（2 个补丁上桌）',
            bullets: const [
              '决策变更：放弃盲目重发，确立 WriteLedger 持久化 + 异常分类记录',
              '共享 Git 新增 2 处改动；工作区并行可写，由 Sol 接着编写单测',
            ],
            refMessageIds: const ['m3', 'm4'],
            boardItemId: 'bi-ledger',
            gitRef: 'a1c9f0e',
            createdAt: at(12, 3),
          ),
          MinuteEntry(
            id: 'min-4p',
            roomId: 'r-retry',
            seq: 7,
            milestoneId: 'ms-4',
            alignedAt: at(31, 20),
            track: MinuteTrack.participant,
            kind: MinuteKind.handoff,
            authorId: 'sol',
            title: '双场景测试已提交，等待用户批准运行并审阅',
            bullets: const [
              '新增 tests/test_retry.py（写入前断网 + 写入后丢回执）',
              '命令 pytest -q tests/test_retry.py 已提交原生审批',
            ],
            refMessageIds: const ['m5'],
            boardItemId: 'bi-tests',
            gitRef: 'a1c9f0e',
            createdAt: at(31, 20),
          ),
          MinuteEntry(
            id: 'min-4s',
            roomId: 'r-retry',
            seq: 8,
            milestoneId: 'ms-4',
            alignedAt: at(31, 20),
            track: MinuteTrack.scribe,
            kind: MinuteKind.handoff,
            authorId: scribeId,
            title: '节点阻塞点对齐：等待用户批准 pytest 执行',
            bullets: const [
              '当前进度：已完成 2 项、待审阅 1 项、待处理 1 项；完成条件 2/3',
              '风险提醒：批准测试后还需关注同项目「发布检查清单」圆桌的回归依赖',
            ],
            refMessageIds: const ['m5'],
            boardItemId: 'bi-tests',
            gitRef: 'a1c9f0e',
            createdAt: at(31, 22),
          ),
        ],
        'r-resume': [
          MinuteEntry(
            id: 'min-rs1p',
            roomId: 'r-resume',
            seq: 1,
            milestoneId: 'ms-rs1',
            alignedAt: at(12),
            track: MinuteTrack.participant,
            kind: MinuteKind.progress,
            authorId: 'carbon',
            title: '建议分块校验改用 xxhash3 并保留 md5 兼容',
            bullets: const ['64 MB 分块测速 9 ms vs 160 ms；Astra 补充 8–64 MB 自适应分块'],
            refMessageIds: const ['rs2', 'rs3'],
            boardItemId: 'bi-xxh3',
            gitRef: 'a1c9f0e',
            createdAt: at(12),
          ),
          MinuteEntry(
            id: 'min-rs1s',
            roomId: 'r-resume',
            seq: 2,
            milestoneId: 'ms-rs1',
            alignedAt: at(12),
            track: MinuteTrack.scribe,
            kind: MinuteKind.progress,
            authorId: scribeId,
            title: '意见收敛对齐：xxhash3 + 自适应分块达成一致',
            bullets: const [
              'Carbon 与 Astra 无分歧，可在共享工作区直接推进校验迁移',
              '共享 Git 并行可写（分支 feat/retry-ledger），两张圆桌可协同推进',
            ],
            refMessageIds: const ['rs2', 'rs3'],
            boardItemId: 'bi-xxh3',
            gitRef: 'a1c9f0e',
            createdAt: at(12, 2),
          ),
        ],
      };

  static List<PermissionOption> standardOptions({List<String>? prefix}) => [
        const PermissionOption(id: 'allow_once', label: '允许一次', kind: PermissionKind.allowOnce),
        const PermissionOption(id: 'allow_session', label: '本会话允许', kind: PermissionKind.allowSession),
        if (prefix != null && prefix.isNotEmpty)
          PermissionOption(
            id: 'allow_prefix',
            label: '总是允许 ${prefix.join(' ')}',
            kind: PermissionKind.allowPrefix,
            prefix: prefix,
          ),
        const PermissionOption(id: 'allow_always', label: '本会话总是允许', kind: PermissionKind.allowAlways),
        const PermissionOption(id: 'reject_once', label: '拒绝', kind: PermissionKind.rejectOnce),
      ];
}

const _retryDiff = '''--- a/src/sync/retry.py
+++ b/src/sync/retry.py
@@ -1,12 +1,27 @@
 import asyncio
+import uuid
+
+from .ledger import WriteLedger


-async def send_with_retry(client, payload, attempts=3):
+async def send_with_retry(client, payload, ledger: WriteLedger, attempts=5):
+    request_id = payload.setdefault("request_id", str(uuid.uuid4()))
+    await ledger.record_pending(request_id, payload)
     for i in range(attempts):
         try:
-            return await client.send(payload)
-        except TimeoutError:
-            await asyncio.sleep(2 ** i)
-    raise
+            ack = await client.send(payload)
+            await ledger.record_result(request_id, ack)
+            return ack
+        except (TimeoutError, ConnectionError) as exc:
+            # 回执可能丢失：重连后先查编号，避免重复写入
+            existing = await client.lookup(request_id)
+            if existing is not None:
+                await ledger.record_result(request_id, existing)
+                return existing
+            ledger.note_failure(request_id, exc)
+            await asyncio.sleep(min(2 ** i, 30))
+    raise RetryExhausted(request_id)''';

const _ledgerDiff = '''--- /dev/null
+++ b/src/sync/ledger.py
@@ -0,0 +1,22 @@
+import json
+import sqlite3
+
+
+class WriteLedger:
+    """持久化请求编号和写入结果，重连后据此去重。"""
+
+    def __init__(self, path: str):
+        self.db = sqlite3.connect(path)
+        self.db.execute(
+            "create table if not exists writes(request_id text primary key, payload text, result text)"
+        )
+
+    async def record_pending(self, request_id: str, payload: dict) -> None:
+        self.db.execute("insert or ignore into writes values (?, ?, null)", (request_id, json.dumps(payload)))
+        self.db.commit()
+
+    async def record_result(self, request_id: str, result: dict) -> None:
+        self.db.execute("update writes set result = ? where request_id = ?", (json.dumps(result), request_id))
+        self.db.commit()
+
+    def note_failure(self, request_id: str, exc: Exception) -> None: ...''';

const _testsDiff = '''--- /dev/null
+++ b/tests/test_retry.py
@@ -0,0 +1,24 @@
+import pytest
+
+from sync.retry import send_with_retry
+from tests.fakes import FlakyClient, MemoryLedger
+
+
+@pytest.mark.asyncio
+async def test_disconnect_before_write():
+    """写入前断网：重发一次，服务端只有一条记录。"""
+    client = FlakyClient(fail_before_write=1)
+    ack = await send_with_retry(client, {"op": "put", "key": "a"}, MemoryLedger())
+    assert ack["ok"]
+    assert client.server_writes == 1
+
+
+@pytest.mark.asyncio
+async def test_ack_lost_after_write():
+    """写入后丢回执：重连先查编号，不再重发。"""
+    client = FlakyClient(drop_ack=1)
+    ack = await send_with_retry(client, {"op": "put", "key": "b"}, MemoryLedger())
+    assert ack["ok"]
+    assert client.server_writes == 1
+    assert client.lookups == 1''';
