# ADR-0011: `relatedNotes.json` 的写入镜像与「音频文件已丢失」的派生渲染

| Field | Value |
|---|---|
| **Status** | ACCEPTED (2026-12-08) |
| **Date** | 2026-12-08 |
| **Supersedes** | — |
| **Superseded-by** | — |
| **Author** | — |
| **Related** | `docs/superpowers/specs/2026-10-22-data-layer-architecture-design.md` §7（P2-2、P2-3）；ADR-0007（读失败 ≠ 空库）；related-notes spec §4.4（关系只测一次，永不重算） |

## Context (one paragraph)

ADR-0007 时代考虑过给 `transcriptions.json` 做 `.bak` 并**否决**了：记录文件是
用户自己的文件，坏了一个还有音频文件兜底，`.bak` 是第二件会过期变质的东西。
但 `relatedNotes.json` 不在同一处境里。它存放的是「这两条笔记相关」的边
（`NoteRelation`），而 §4.4 锁定了每对笔记的相似度**只测一次**、永不重算——
删除一条笔记的边也不会在取消归档时重建。文件丢了，里面的每条边都永久丢失，
没有任何便宜的重算路径。`transcriptions.json` 的否决理由（"第二件会过期的
东西"）在这里权重完全不同：原件一旦丢失**不可再生**，`.bak` 不是冗余，是唯一
的恢复源。同一时期，另一个小缺口也一直在：一条记录指向的 `.m4a` 文件被
外部删除（用户在 Files App 里清理、同步冲突吃掉文件）后，详情页仍然渲染
播放条——`AudioPlayerManager.play` 静默失败，用户面对的是一个点了没反应的
按钮，没有任何一句话告诉他发生了什么。

## Decision

**两个小改动，各自独立：**

1. **`relatedNotes.json` 每次成功写入后，把同一份字节原子镜像到
   `relatedNotes.json.bak`。** 读取时：主文件**缺失** → 走镜像，镜像也没有
   则照旧返回 `[]`；主文件**存在但不可解码** → 先试镜像，镜像可用则返回
   镜像内容，两边都坏则照旧抛出主文件的错误。读取**永不原地修复**——损坏的
   字节留给用户在 Files App 里查看；下一条成功的写入（`upsert` /
   `removeAll`）会经镜像合并后重写出干净的主文件，自愈发生在写路径而不是读
   路径。镜像写失败只记日志、**绝不**让主写入失败。
2. **「音频文件已丢失」是派生状态，不落盘。**
   `TranscriptionStorage.audioFileMissing(for:)` 每次读取时检查
   `Recordings/{uuid}.m4a` 是否存在；详情页据此把播放条替换成
   「音频文件已丢失」提示，并隐藏「在线升级识别」按钮。

### Locked

1. **`.bak` 只属于 `relatedNotes.json`，不得扩散到其他文件。** `transcriptions.json`
   的否决理由不变（ADR-0007 已让记录文件的损坏"响"而不是"哑"）。这条是
   CLAUDE.md「Don't keep a `.bak` copy of `transcriptions.json`」的**唯一
   例外**，例外理由是关系的不可重算性，不是备份的一般好处。
2. **镜像写失败不得让主写入失败。** 镜像存在的意义是保住可恢复性，它自己的
   失败只是把可恢复性降级，不能制造新的故障面。下一条成功写入会重试镜像。
3. **读取不修复。** 主文件损坏时，读取可以走镜像取数，但不许把损坏的主文件
   原地重写。损坏字节是用户判断"发生了什么"的唯一线索，读路径无权处置它；
   这与 ADR-0007 rule 1 的精神一致——损坏状态必须对用户可见。
4. **`related(to:)` 仍然永不抛出。** 镜像只是给它多了一层数据来源（spec §6
   的读/渲染策略与 Ruling M 不变）；损坏且无可用镜像时照旧返回 `[]`、隐藏
   关联区块。
5. **「音频已丢失」必须派生，不得持久化。** 文件可能回来（用户还原、iCloud
   下载完成）；落一个 tombstone 就要为它再造一条恢复路径。派生状态在每次
   打开详情页时重算，文件回来了播放条自然回来。
6. **丢失态只影响播放与在线重识别入口，不影响正文与归档。** 文字内容完整
   保留；归档、编辑、分享照常。明确**不做**的：sweep / 重试队列不过滤丢失
   音频的记录（ADR-0005/0006 已锁定该领域，识别失败的代价是几次廉价失败加
   日志），库列表行不渲染丢失态。

### Not locked (deliberately)

- 提示文案的具体措辞（`Detail.Audio.Missing.*`，zh-Hans 与 en 各一份）。
- 镜像的文件名后缀（当前 `.bak`，跟随主文件名派生，测试 seam 自动获得）。

## Consequences

**Good**

- 同步冲突或手动误删吃掉 `relatedNotes.json` 后，关联区块在下一次打开时
  直接恢复，用户无感。
- 主文件损坏不再让关联区块消失——读取退到镜像，下一条写入顺手把主文件
  修好。
- 音频被外部删除的记录从「点了没反应」变成一句话说明，正文与归档不受影响；
  文件回来了界面自动复原。

**Bad / accepted**

- 每条边的落盘从一次写变成两次写（`.atomic` 各一次）。文件只有几 KB，代价
  可忽略。
- 文件夹里多出一个用户可见的 `.bak` 文件。这是设计的一部分，不是垃圾——
  已在 CLAUDE.md 的 Don't-do 条目里标注，防止后续 agent 当作遗留清理掉。
- `loadAll()` 在主文件缺失/损坏时多一次文件读取。低频路径，可忽略。

## Verification

- `ios/AudioNoteTests/RelatedNotesStorageTests.swift` — P2-3 新增 6 个测试
  （镜像落盘、主缺失走镜像、主损坏走镜像且字节不动、`related(to:)` 走镜像、
  双坏抛错、损坏后 upsert 自愈、镜像写失败不拖垮主写入），先行**红**后实现
  转**绿**；既有 12 个测试（含 corrupt→empty 的 Ruling M 契约）全部保持通过。
- `ios/AudioNoteTests/TranscriptionStorageTests.swift` — P2-2 新增 3 个测试
  （无音频引用恒 false、文件在 false、文件丢 true），API 先行编译红后实现
  转绿。
- UI 半部分（提示条替换播放条、在线升级按钮隐藏）为 build-verified only
  ——本项目无 UI 测试 target（ADR-0007 同一先例）。
- 全量套件 298 个测试，1 个失败为 `TagChipOrderTests.testTiesBreakByScoreThenAlphabetically`
  在干净 `main` 上同样失败的既有环境性失败（中文排序按 Unicode 码点而非
  拼音，与本次改动无关）。

## Amendment log

- **2026-12-08.** Original. P2-2、P2-3 落地，spec §7 两行翻 IMPLEMENTED，
  CLAUDE.md「Open work」对应行删除。
