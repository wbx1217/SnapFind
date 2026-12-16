use rustc_hash::FxHashMap;
use std::cmp::Ordering as CmpOrdering;
use std::sync::atomic::{AtomicI64, AtomicU32, AtomicU64, Ordering};
use std::sync::Arc;

/// 把 `u64` 扫描代压到 30 位非零整数，最高两位分别留给 failed 与 inherited 标记。
/// - `0`：未确认哨兵；
/// - `INHERITED_BIT`（`gen == 0` 时）：从快照恢复的已校验历史条目（`is_verified` 仍为 false，`is_ever_verified` 为 true）；
/// - `pack_gen(gen) | INHERITED_BIT`：本代经目录 `dir_mtime` 剪枝可信继承（对排序/筛选/Treemap 有效，视口水合仍会实时升级）；
/// - `pack_gen(gen)`：本代经真实 `statx`/`fstatat` 或水合确认（live-verified）；
/// - `pack_gen(gen) | FAILED_BIT`：本代 stat 失败。
const GEN_MASK: u32 = 0x3FFF_FFFF;
const INHERITED_BIT: u32 = 0x4000_0000;
const FAILED_BIT: u32 = 0x8000_0000;

#[inline]
fn pack_gen(gen: u64) -> u32 {
    if gen == 0 {
        return 0;
    }
    let lo = (gen as u32) & GEN_MASK;
    if lo == 0 { 1 } else { lo }
}

/// 元数据格：`size` / `mtime` 用 seqlock + 原子状态位承载，使校准与水合可以
/// 「锁外 stat、无撕裂读、verified 与 failed 严格互斥」。
///
/// 布局保持 24 字节，20 万条仍仅占 4.8MB 且贴合 64B 缓存行。
#[derive(Debug)]
pub struct MetaCell {
    size: AtomicU64,
    mtime: AtomicI64,
    /// 单字同时表达 `verified`（最高位 0）与 `failed`（最高位 1），保证数学上互斥。
    state: AtomicU32,
    /// 奇数为写进行中、偶数为稳定态；保证 `load()` 永不读到撕裂的 `(size, mtime)`。
    seq: AtomicU32,
}

impl MetaCell {
    /// 新建。`state = 0` 表示从未确认过。
    pub fn new(size: u64, mtime: i64) -> Self {
        Self {
            size: AtomicU64::new(size),
            mtime: AtomicI64::new(mtime),
            state: AtomicU32::new(0),
            seq: AtomicU32::new(0),
        }
    }

    /// 从快照恢复：若快照记录该条曾校验过，置 `INHERITED_BIT`（`gen == 0`，
    /// 因此 `is_verified(any_gen)` 仍为 false，但 `is_ever_verified()` 为 true 供增量扫描剪枝判定）。
    pub fn new_restored(size: u64, mtime: i64, ever_verified: bool) -> Self {
        Self {
            size: AtomicU64::new(size),
            mtime: AtomicI64::new(mtime),
            state: AtomicU32::new(if ever_verified { INHERITED_BIT } else { 0 }),
            seq: AtomicU32::new(0),
        }
    }

    /// 本代增量剪枝直接继承：跳过 `fstatat`，对排序/筛选/Treemap 有效，视口水合仍会实时升级。
    pub fn new_inherited(size: u64, mtime: i64, gen: u64) -> Self {
        let st = if gen == 0 {
            INHERITED_BIT
        } else {
            pack_gen(gen) | INHERITED_BIT
        };
        Self {
            size: AtomicU64::new(size),
            mtime: AtomicI64::new(mtime),
            state: AtomicU32::new(st),
            seq: AtomicU32::new(0),
        }
    }

    /// 原子写入：通过 `seq` 自旋短锁串行化同格极罕见的并发写（校准与水合撞同文件），
    /// 保证读者看到的 `(size, mtime)` 始终成对一致，且写入后 `state` 为 verified。
    pub fn store(&self, size: u64, mtime: i64, gen: u64) {
        let mut s = self.seq.load(Ordering::Relaxed);
        loop {
            if s & 1 != 0 {
                std::hint::spin_loop();
                s = self.seq.load(Ordering::Relaxed);
                continue;
            }
            match self.seq.compare_exchange_weak(
                s,
                s.wrapping_add(1),
                Ordering::AcqRel,
                Ordering::Relaxed,
            ) {
                Ok(_) => break,
                Err(next) => s = next,
            }
        }
        // Release fence 确保后续 Relaxed 写 size/mtime 不会重排到奇数 seq 之前，
        // 防止读者在 seq 变奇前读到半写入的数据。
        std::sync::atomic::fence(Ordering::Release);
        self.size.store(size, Ordering::Relaxed);
        self.mtime.store(mtime, Ordering::Relaxed);
        self.state.store(pack_gen(gen), Ordering::Release);
        self.seq.store(s.wrapping_add(2), Ordering::Release);
    }

    /// 标记「本轮已尝试过，但 stat 失败」，保留原有 size/mtime 不清零。
    /// 若同一代次已被并发路径成功 verify，或已被更新代次处理过，则不覆盖为旧代 failed。
    pub fn mark_failed(&self, gen: u64) {
        let g = pack_gen(gen);
        if g == 0 {
            return;
        }
        let failed = g | FAILED_BIT;
        let mut cur = self.state.load(Ordering::Acquire);
        while cur != g {
            let cur_gen = cur & GEN_MASK;
            if cur_gen > g {
                return;
            }
            match self.state.compare_exchange_weak(
                cur,
                failed,
                Ordering::Release,
                Ordering::Acquire,
            ) {
                Ok(_) => break,
                Err(next) => cur = next,
            }
        }
    }

    /// 无锁一致读取一对 `(size, mtime)`，若恰逢写中则自旋重试。
    #[inline]
    pub fn load(&self) -> (u64, i64) {
        loop {
            let s1 = self.seq.load(Ordering::Acquire);
            if s1 & 1 != 0 {
                std::hint::spin_loop();
                continue;
            }
            let size = self.size.load(Ordering::Relaxed);
            let mtime = self.mtime.load(Ordering::Relaxed);
            std::sync::atomic::fence(Ordering::Acquire);
            let s2 = self.seq.load(Ordering::Relaxed);
            if s1 == s2 {
                return (size, mtime);
            }
        }
    }

    /// 该条在本代是否有效（本代实测校验，或本代增量可信继承）。
    #[inline]
    pub fn is_verified(&self, gen: u64) -> bool {
        let g = pack_gen(gen);
        if g == 0 {
            return false;
        }
        let s = self.state.load(Ordering::Acquire);
        s == g || s == (g | INHERITED_BIT)
    }

    /// 该条在本代是否已经过真实磁盘 `stat` 确认（不含继承态）。
    #[inline]
    pub fn is_live_verified(&self, gen: u64) -> bool {
        let g = pack_gen(gen);
        g != 0 && self.state.load(Ordering::Acquire) == g
    }

    /// 该条是否曾在任意代被成功确认过（供 Snapshot V3 落盘与下次增量剪枝判定）。
    #[inline]
    pub fn is_ever_verified(&self) -> bool {
        let s = self.state.load(Ordering::Acquire);
        (s & FAILED_BIT) == 0 && ((s & GEN_MASK) != 0 || (s & INHERITED_BIT) != 0)
    }

    /// 本代是否已尝试过 stat 但失败。
    #[inline]
    pub fn is_failed(&self, gen: u64) -> bool {
        let g = pack_gen(gen);
        g != 0 && self.state.load(Ordering::Acquire) == (g | FAILED_BIT)
    }

    /// 本代是否已处理过（实测校验、继承或失败都算）。
    #[inline]
    pub fn is_attempted(&self, gen: u64) -> bool {
        let g = pack_gen(gen);
        g != 0 && (self.state.load(Ordering::Acquire) & GEN_MASK) == g
    }

    /// 本代是否已真实触盘尝试过（实测校验或失败；继承态返回 false，让视口水合实时升级）。
    #[inline]
    pub fn is_live_attempted(&self, gen: u64) -> bool {
        let g = pack_gen(gen);
        if g == 0 {
            return false;
        }
        let s = self.state.load(Ordering::Acquire);
        s == g || s == (g | FAILED_BIT)
    }
}

/// 目录级原子时间戳（16 字节/目录）：供增量扫描 `plocate` 剪枝与 Snapshot V3 持久化。
#[derive(Debug)]
pub struct DirMeta {
    mtime: AtomicI64,
    ctime: AtomicI64,
}

impl DirMeta {
    pub fn new(mtime: i64, ctime: i64) -> Self {
        Self {
            mtime: AtomicI64::new(mtime),
            ctime: AtomicI64::new(ctime),
        }
    }

    #[inline]
    pub fn load(&self) -> (i64, i64) {
        (
            self.mtime.load(Ordering::Acquire),
            self.ctime.load(Ordering::Acquire),
        )
    }

    #[inline]
    pub fn store(&self, mtime: i64, ctime: i64) {
        self.mtime.store(mtime, Ordering::Release);
        self.ctime.store(ctime, Ordering::Release);
    }
}

/// 32-bit 字符存在位掩码：
/// - `bit 0..25`: ASCII `a`..`z`
/// - `bit 26..30`: 数字 `0`..`9` 映射到 5 bit
/// - `bit 31`: 含非 ASCII 字符
pub const MASK_NON_ASCII: u32 = 1 << 31;

#[inline]
pub fn char_mask(s: &str) -> u32 {
    let mut mask = 0u32;
    for &b in s.as_bytes() {
        if b.is_ascii_lowercase() {
            mask |= 1 << (b - b'a');
        } else if b.is_ascii_uppercase() {
            mask |= 1 << (b - b'A');
        } else if b.is_ascii_digit() {
            mask |= 1 << (26 + (b - b'0') / 2);
        } else if b >= 0x80 {
            mask |= MASK_NON_ASCII;
        }
    }
    mask
}

/// 唯一小写文件名表项（16B）：跨目录同名文件共享一份小写文本、字符掩码与拼音拼写。
#[derive(Clone, Copy, Debug)]
pub struct UniqueName {
    pub lower_off: u32,
    pub char_mask: u32,
    /// 在 `pinyin_arena` 中的起始偏移；`u32::MAX` 表示无拼音拼写（纯 ASCII 或无汉字）。
    pub pinyin_off: u32,
    pub name_len: u16,
    pub _pad: u16,
}

/// 遍历某个唯一名在 `pinyin_arena` 中的所有拼写，零堆分配。
pub struct PinyinSpellings<'a> {
    bytes: &'a [u8],
    pos: usize,
    remaining: u8,
}

impl<'a> Iterator for PinyinSpellings<'a> {
    type Item = &'a str;

    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        if self.remaining == 0 || self.pos + 2 > self.bytes.len() {
            return None;
        }
        let len = u16::from_le_bytes([self.bytes[self.pos], self.bytes[self.pos + 1]]) as usize;
        let start = self.pos + 2;
        let end = start.checked_add(len)?;
        let slice = self.bytes.get(start..end)?;
        self.pos = end;
        self.remaining -= 1;
        // SAFETY: `pinyin_arena` 仅写入合法 ASCII/UTF-8 拼写。
        Some(unsafe { std::str::from_utf8_unchecked(slice) })
    }
}

/// 16 字节紧凑条目：零独立堆分配，4 条塞满一条 64B CPU 缓存行。
///
/// `orig_off == u32::MAX` 表示原始文件名本身就是 ASCII 小写，与 `lower_arena` 共享同一段字节，
/// 省去一半文件名内存。
#[derive(Clone, Copy, Debug)]
pub struct CompactEntry {
    pub parent_id: u32,
    pub name_id: u32,
    pub orig_off: u32,
    pub name_len: u16,
    pub kind: u8,
    pub(crate) _pad: u8,
}

/// 不可变命名空间 + 无锁原子元数据存储。
///
/// 采用「唯一小写名池 + 32-bit char_mask + 按需拼音池 + 16B CompactEntry + 24B MetaCell」：
/// - 跨目录同名文件（`index.ts`、`README.md` 等）共享唯一名与拼音拼写，大幅抵消拼音索引内存；
/// - 搜索时只需 `Arc::clone(&store)` **1 次**（O(1)）；
/// - `dir_offsets`/`dir_docs` 天然按目录聚合，直接给阶段 2 与 `hydrate_paths` 提供 O(1) 目录定位。
pub struct IndexStore {
    /// 去重后的父目录路径表。
    pub dirs: Vec<Arc<str>>,
    /// 目录级原子时间戳 `(dir_mtime, dir_ctime)`，与 `dirs` 等长。
    pub dir_metas: Vec<DirMeta>,
    /// 若由 Snapshot V3 恢复，记录快照落盘时刻（Unix 秒），供 `racy-git` 2 秒防竞争窗口判定。
    pub saved_at_sec: i64,
    /// 快照配置指纹是否与当前扫描配置一致（不一致时禁用目录剪枝）。
    pub config_matches_snapshot: bool,
    /// 父目录路径 → `dir_id`。
    dir_by_path: FxHashMap<Arc<str>, u32>,
    /// CSR 目录→子条目索引：`dir_docs[dir_offsets[d]..dir_offsets[d+1]]` 是目录 `d` 下的全部 `doc_id`。
    dir_offsets: Vec<u32>,
    dir_docs: Vec<u32>,
    /// 唯一小写名表（16B/唯一名）。
    pub unique_names: Vec<UniqueName>,
    /// 连续存放去重后的 ASCII 小写文件名（UTF-8）。
    lower_arena: Vec<u8>,
    /// 仅存放含大写 ASCII 的原始文件名（UTF-8）。
    orig_arena: Vec<u8>,
    /// 仅存放含汉字唯一名的拼音拼写块：`[pinyin_mask: u32][count: u8]([len: u16][bytes])*`。
    pinyin_arena: Vec<u8>,
    /// 紧凑条目数组（16B/条）。
    pub entries: Vec<CompactEntry>,
    /// 对应的无锁元数据数组（24B/条，校准与水合可直接原子写回）。
    pub metas: Vec<MetaCell>,
}

impl IndexStore {
    pub fn empty() -> Self {
        Self {
            dirs: Vec::new(),
            dir_metas: Vec::new(),
            saved_at_sec: 0,
            config_matches_snapshot: false,
            dir_by_path: FxHashMap::default(),
            dir_offsets: vec![0],
            dir_docs: Vec::new(),
            unique_names: Vec::new(),
            lower_arena: Vec::new(),
            orig_arena: Vec::new(),
            pinyin_arena: Vec::new(),
            entries: Vec::new(),
            metas: Vec::new(),
        }
    }

    #[inline]
    pub fn dir_meta(&self, dir_id: u32) -> (i64, i64) {
        self.dir_metas
            .get(dir_id as usize)
            .map_or((0, 0), DirMeta::load)
    }

    #[inline]
    pub fn set_dir_meta(&self, dir_id: u32, mtime: i64, ctime: i64) {
        if let Some(dm) = self.dir_metas.get(dir_id as usize) {
            dm.store(mtime, ctime);
        }
    }

    /// 判断目录 `dir_id` 下全部非文件夹直属条目是否都曾被校验过。
    pub fn dir_all_files_ever_verified(&self, dir_id: u32) -> bool {
        let docs = self.docs_in_dir(dir_id);
        for &doc_id in docs {
            let idx = doc_id as usize;
            if u32::from(self.entries[idx].kind) == crate::file_kind::KIND_FOLDER {
                continue;
            }
            if !self.metas[idx].is_ever_verified() {
                return false;
            }
        }
        true
    }

    /// 供 Snapshot V3 零拷贝落盘读取只读 arena。
    #[inline]
    pub(crate) fn arenas(&self) -> (&[u8], &[u8], &[u8]) {
        (&self.lower_arena, &self.orig_arena, &self.pinyin_arena)
    }

    /// 供 Snapshot V3 直接组装已构建完成的 `IndexStore`（零哈希去重、零拼音重算、零排序）。
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn from_snapshot_v3(
        dirs: Vec<Arc<str>>,
        dir_metas: Vec<DirMeta>,
        dir_by_path: FxHashMap<Arc<str>, u32>,
        dir_offsets: Vec<u32>,
        dir_docs: Vec<u32>,
        unique_names: Vec<UniqueName>,
        lower_arena: Vec<u8>,
        orig_arena: Vec<u8>,
        pinyin_arena: Vec<u8>,
        entries: Vec<CompactEntry>,
        metas: Vec<MetaCell>,
        saved_at_sec: i64,
        config_matches_snapshot: bool,
    ) -> Self {
        Self {
            dirs,
            dir_metas,
            saved_at_sec,
            config_matches_snapshot,
            dir_by_path,
            dir_offsets,
            dir_docs,
            unique_names,
            lower_arena,
            orig_arena,
            pinyin_arena,
            entries,
            metas,
        }
    }

    #[inline]
    pub fn unique_name_count(&self) -> usize {
        self.unique_names.len()
    }

    #[inline]
    pub fn unique_name_lower(&self, name_id: u32) -> &str {
        let u = &self.unique_names[name_id as usize];
        let start = u.lower_off as usize;
        let end = start + u.name_len as usize;
        // SAFETY: 写入 `lower_arena` 时只从合法 `&str` 写入。
        unsafe { std::str::from_utf8_unchecked(&self.lower_arena[start..end]) }
    }

    #[inline]
    pub fn unique_name_mask(&self, name_id: u32) -> u32 {
        self.unique_names[name_id as usize].char_mask
    }

    #[inline]
    pub fn unique_name_pinyin_mask(&self, name_id: u32) -> u32 {
        let off = self.unique_names[name_id as usize].pinyin_off;
        if off == u32::MAX {
            return 0;
        }
        let i = off as usize;
        u32::from_le_bytes([
            self.pinyin_arena[i],
            self.pinyin_arena[i + 1],
            self.pinyin_arena[i + 2],
            self.pinyin_arena[i + 3],
        ])
    }

    #[inline]
    pub fn unique_name_spellings(&self, name_id: u32) -> PinyinSpellings<'_> {
        let off = self.unique_names[name_id as usize].pinyin_off;
        if off == u32::MAX {
            return PinyinSpellings {
                bytes: &[],
                pos: 0,
                remaining: 0,
            };
        }
        let i = off as usize;
        let count = self.pinyin_arena[i + 4];
        PinyinSpellings {
            bytes: &self.pinyin_arena[i + 5..],
            pos: 0,
            remaining: count,
        }
    }

    /// 估算 `IndexStore` 核心向量/字节池占用的堆内存（用于性能与内存回归测试）。
    #[cfg(test)]
    pub fn approx_heap_bytes(&self) -> usize {
        self.dirs.capacity() * std::mem::size_of::<Arc<str>>()
            + self.dir_offsets.capacity() * std::mem::size_of::<u32>()
            + self.dir_docs.capacity() * std::mem::size_of::<u32>()
            + self.unique_names.capacity() * std::mem::size_of::<UniqueName>()
            + self.lower_arena.capacity()
            + self.orig_arena.capacity()
            + self.pinyin_arena.capacity()
            + self.entries.capacity() * std::mem::size_of::<CompactEntry>()
            + self.metas.capacity() * std::mem::size_of::<MetaCell>()
    }

    #[inline]
    pub fn len(&self) -> usize {
        self.entries.len()
    }

    #[inline]
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }

    #[inline]
    pub fn dir_count(&self) -> usize {
        self.dirs.len()
    }

    #[inline]
    pub fn dir_path(&self, dir_id: u32) -> &str {
        self.dirs[dir_id as usize].as_ref()
    }

    /// 返回目录 `dir_id` 下的全部 `doc_id` 切片。
    #[inline]
    pub fn docs_in_dir(&self, dir_id: u32) -> &[u32] {
        let d = dir_id as usize;
        let start = self.dir_offsets[d] as usize;
        let end = self.dir_offsets[d + 1] as usize;
        &self.dir_docs[start..end]
    }

    #[inline]
    pub fn name_lower(&self, idx: usize) -> &str {
        self.unique_name_lower(self.entries[idx].name_id)
    }

    #[inline]
    pub fn name(&self, idx: usize) -> &str {
        let e = &self.entries[idx];
        if e.orig_off == u32::MAX {
            self.unique_name_lower(e.name_id)
        } else {
            let start = e.orig_off as usize;
            let len = e.name_len as usize;
            unsafe { std::str::from_utf8_unchecked(&self.orig_arena[start..start + len]) }
        }
    }

    #[inline]
    pub fn kind(&self, idx: usize) -> u32 {
        u32::from(self.entries[idx].kind)
    }

    /// 按需拼装完整路径。只用于最终入选的 ≤ 200 条搜索命中与快照落盘。
    pub fn full_path(&self, idx: usize) -> String {
        let e = &self.entries[idx];
        join_dir_name(self.dir_path(e.parent_id), self.name(idx))
    }

    /// 零分配比较两条记录的完整路径字典序（用于排序 tie-breaker）。
    #[inline]
    pub fn compare_path(&self, a: usize, b: usize) -> CmpOrdering {
        let ea = &self.entries[a];
        let eb = &self.entries[b];
        if ea.parent_id == eb.parent_id {
            return self.name(a).cmp(self.name(b));
        }
        let da = self.dir_path(ea.parent_id);
        let db = self.dir_path(eb.parent_id);
        let na = self.name(a);
        let nb = self.name(b);
        // 比较 "dir/name" 而不分配 String：分段迭代器比较（绝大多数在 dir 阶段就分出胜负）。
        let sep_a = sep_for_dir(da);
        let sep_b = sep_for_dir(db);
        let iter_a = da.bytes().chain(sep_a).chain(na.bytes());
        let iter_b = db.bytes().chain(sep_b).chain(nb.bytes());
        iter_a.cmp(iter_b)
    }

    /// 按目录路径查找 `dir_id`。
    #[inline]
    pub fn dir_id_of(&self, dir_path: &str) -> Option<u32> {
        self.dir_by_path.get(dir_path).copied()
    }

    /// 按完整路径查找 `doc_id`：先查 `dir_by_path`（仅几千目录），再在已排序的单目录切片上二分查找 O(log K)。
    pub fn find_by_path(&self, path: &str) -> Option<usize> {
        let (dir, name) = split_parent_name(path);
        let dir_id = self.dir_id_of(dir)?;
        self.find_in_dir(dir_id, name)
    }

    /// 在已知 `dir_id` 的有序目录切片上二分查找文件名。
    #[inline]
    pub fn find_in_dir(&self, dir_id: u32, name: &str) -> Option<usize> {
        let docs = self.docs_in_dir(dir_id);
        docs.binary_search_by(|&doc_id| self.name(doc_id as usize).cmp(name))
            .ok()
            .map(|pos| docs[pos] as usize)
    }

    /// 已知旧索引 `dir_id` 时二分查 `(kind, size, mtime)`，避免重扫大目录 O(N²) 退化。
    #[inline]
    pub fn lookup_meta_by_dir_id(&self, dir_id: u32, name: &str) -> Option<(u8, u64, i64)> {
        let idx = self.find_in_dir(dir_id, name)?;
        let (size, mtime) = self.metas[idx].load();
        Some((self.entries[idx].kind, size, mtime))
    }
}

/// 批量构建 `IndexStore`：全程零单条堆分配，结束时 O(N) 建出 CSR 目录索引。
pub struct IndexBuilder {
    dirs: Vec<Arc<str>>,
    dir_metas: Vec<(i64, i64)>,
    dir_by_path: FxHashMap<Arc<str>, u32>,
    unique_names: Vec<UniqueName>,
    lower_arena: Vec<u8>,
    orig_arena: Vec<u8>,
    pinyin_arena: Vec<u8>,
    /// 临时去重表：按 `hash(lower_name)` 映射到 `name_id`，碰撞时落入 `name_overflow`。
    name_by_hash: FxHashMap<u64, u32>,
    name_overflow: FxHashMap<u64, Vec<u32>>,
    /// 每个 `name_id` 首次写入 `orig_arena` 的偏移（用于复用常见大小写如 `README.md`）。
    first_orig_off: Vec<u32>,
    /// 复用栈上小写化缓冲，避免每条文件分配 String。
    lower_scratch: Vec<u8>,
    entries: Vec<CompactEntry>,
    metas: Vec<MetaCell>,
    /// 临时防重表：绝大多数 `(parent_id, hash)` 无碰撞，直接内联存单个 `doc_id: u32`（零 Vec 堆分配）；
    /// 仅发生 64-bit 哈希碰撞时才落入 `seen_overflow`。
    seen_in_dir: FxHashMap<(u32, u64), u32>,
    seen_overflow: FxHashMap<(u32, u64), Vec<u32>>,
    dropped_overlong: usize,
}

impl IndexBuilder {
    pub fn with_capacity(est_entries: usize) -> Self {
        let est_unique = (est_entries / 2).max(16);
        Self {
            dirs: Vec::with_capacity((est_entries / 20).max(16)),
            dir_metas: Vec::with_capacity((est_entries / 20).max(16)),
            dir_by_path: FxHashMap::default(),
            unique_names: Vec::with_capacity(est_unique),
            lower_arena: Vec::with_capacity(est_unique * 20),
            orig_arena: Vec::with_capacity(est_entries * 4),
            pinyin_arena: Vec::with_capacity(est_unique * 8),
            name_by_hash: FxHashMap::with_capacity_and_hasher(est_unique, Default::default()),
            name_overflow: FxHashMap::default(),
            first_orig_off: Vec::with_capacity(est_unique),
            lower_scratch: Vec::with_capacity(256),
            entries: Vec::with_capacity(est_entries),
            metas: Vec::with_capacity(est_entries),
            seen_in_dir: FxHashMap::with_capacity_and_hasher(est_entries, Default::default()),
            seen_overflow: FxHashMap::default(),
            dropped_overlong: 0,
        }
    }

    fn intern_unique_name(&mut self, lower_bytes: &[u8]) -> Option<u32> {
        let h = hash_bytes(lower_bytes);
        if let Some(&first_id) = self.name_by_hash.get(&h) {
            if unique_name_slice(&self.unique_names[first_id as usize], &self.lower_arena)
                == lower_bytes
            {
                return Some(first_id);
            }
            if let Some(bucket) = self.name_overflow.get(&h) {
                for &id in bucket {
                    if unique_name_slice(&self.unique_names[id as usize], &self.lower_arena)
                        == lower_bytes
                    {
                        return Some(id);
                    }
                }
            }
            let id = self.alloc_unique_name(lower_bytes)?;
            self.name_overflow.entry(h).or_default().push(id);
            return Some(id);
        }
        let id = self.alloc_unique_name(lower_bytes)?;
        self.name_by_hash.insert(h, id);
        Some(id)
    }

    fn alloc_unique_name(&mut self, lower_bytes: &[u8]) -> Option<u32> {
        if self.lower_arena.len() + lower_bytes.len() > u32::MAX as usize {
            return None;
        }
        let lower_off = self.lower_arena.len() as u32;
        self.lower_arena.extend_from_slice(lower_bytes);
        // SAFETY: 调用方传入合法 UTF-8 `name`，ASCII 小写化保持 UTF-8 合法性。
        let lower_str = unsafe { std::str::from_utf8_unchecked(lower_bytes) };
        let mask = char_mask(lower_str);

        let pinyin_off = if (mask & MASK_NON_ASCII) != 0 && crate::pinyin::has_han(lower_str) {
            let spellings = crate::pinyin::spellings(lower_str);
            if spellings.is_empty() {
                u32::MAX
            } else {
                let mut py_mask = 0u32;
                for sp in &spellings {
                    py_mask |= char_mask(sp);
                }
                let off = self.pinyin_arena.len() as u32;
                self.pinyin_arena.extend_from_slice(&py_mask.to_le_bytes());
                self.pinyin_arena.push(spellings.len() as u8);
                for sp in &spellings {
                    let len = sp.len().min(u16::MAX as usize) as u16;
                    self.pinyin_arena.extend_from_slice(&len.to_le_bytes());
                    self.pinyin_arena
                        .extend_from_slice(&sp.as_bytes()[..len as usize]);
                }
                off
            }
        } else {
            u32::MAX
        };

        let id = self.unique_names.len() as u32;
        self.unique_names.push(UniqueName {
            lower_off,
            char_mask: mask,
            pinyin_off,
            name_len: lower_bytes.len() as u16,
            _pad: 0,
        });
        self.first_orig_off.push(u32::MAX);
        Some(id)
    }

    /// 注册或复用父目录 ID。
    pub fn intern_dir(&mut self, dir: &str) -> u32 {
        if let Some(&id) = self.dir_by_path.get(dir) {
            return id;
        }
        let id = self.dirs.len() as u32;
        let arc: Arc<str> = Arc::from(dir);
        self.dir_by_path.insert(Arc::clone(&arc), id);
        self.dirs.push(arc);
        self.dir_metas.push((0, 0));
        id
    }

    pub fn set_dir_meta(&mut self, dir_id: u32, mtime: i64, ctime: i64) {
        if let Some(slot) = self.dir_metas.get_mut(dir_id as usize) {
            *slot = (mtime, ctime);
        }
    }

    /// 推入一条记录。若同目录已有同名条目（多根重叠 / 快照重复）则忽略并返回 `false`。
    pub fn push_in_dir(
        &mut self,
        parent_id: u32,
        name: &str,
        kind: u32,
        size: u64,
        mtime: i64,
    ) -> bool {
        self.push_in_dir_cell(parent_id, name, kind, MetaCell::new(size, mtime))
    }

    pub fn push_in_dir_restored(
        &mut self,
        parent_id: u32,
        name: &str,
        kind: u32,
        size: u64,
        mtime: i64,
        ever_verified: bool,
    ) -> bool {
        self.push_in_dir_cell(
            parent_id,
            name,
            kind,
            MetaCell::new_restored(size, mtime, ever_verified),
        )
    }

    pub fn push_in_dir_inherited(
        &mut self,
        parent_id: u32,
        name: &str,
        kind: u32,
        size: u64,
        mtime: i64,
        gen: u64,
    ) -> bool {
        self.push_in_dir_cell(
            parent_id,
            name,
            kind,
            MetaCell::new_inherited(size, mtime, gen),
        )
    }

    fn push_in_dir_cell(
        &mut self,
        parent_id: u32,
        name: &str,
        kind: u32,
        cell: MetaCell,
    ) -> bool {
        if name.is_empty() {
            return false;
        }
        if name.len() > u16::MAX as usize {
            self.dropped_overlong += 1;
            return false;
        }
        if self.lower_arena.len() + name.len() > u32::MAX as usize {
            return false;
        }
        // 快速防重：对 `(parent_id, hash(name))` 查单槽；碰撞时查 overflow。
        let h = hash_bytes(name.as_bytes());
        let key = (parent_id, h);
        let collided_first = if let Some(&first_id) = self.seen_in_dir.get(&key) {
            let e = &self.entries[first_id as usize];
            if e.name_len as usize == name.len()
                && entry_name_slice(e, &self.unique_names, &self.lower_arena, &self.orig_arena)
                    == name.as_bytes()
            {
                return false;
            }
            if let Some(bucket) = self.seen_overflow.get(&key) {
                for &existing in bucket {
                    let oe = &self.entries[existing as usize];
                    if oe.name_len as usize == name.len()
                        && entry_name_slice(
                            oe,
                            &self.unique_names,
                            &self.lower_arena,
                            &self.orig_arena,
                        ) == name.as_bytes()
                    {
                        return false;
                    }
                }
            }
            true
        } else {
            false
        };

        let has_upper = name.bytes().any(|b| b.is_ascii_uppercase());
        self.lower_scratch.clear();
        if has_upper {
            self.lower_scratch
                .extend(name.bytes().map(|b| b.to_ascii_lowercase()));
        } else {
            self.lower_scratch.extend_from_slice(name.as_bytes());
        }
        let lower_tmp = std::mem::take(&mut self.lower_scratch);
        let name_id = self.intern_unique_name(&lower_tmp);
        self.lower_scratch = lower_tmp;
        let Some(name_id) = name_id else {
            return false;
        };

        let doc_id = self.entries.len() as u32;
        let orig_off = if has_upper {
            let cached = self.first_orig_off[name_id as usize];
            if cached != u32::MAX
                && &self.orig_arena[cached as usize..cached as usize + name.len()]
                    == name.as_bytes()
            {
                cached
            } else {
                if self.orig_arena.len() + name.len() > u32::MAX as usize {
                    return false;
                }
                let off = self.orig_arena.len() as u32;
                self.orig_arena.extend_from_slice(name.as_bytes());
                if cached == u32::MAX {
                    self.first_orig_off[name_id as usize] = off;
                }
                off
            }
        } else {
            u32::MAX
        };
        self.entries.push(CompactEntry {
            parent_id,
            name_id,
            orig_off,
            name_len: name.len() as u16,
            kind: kind as u8,
            _pad: 0,
        });
        self.metas.push(cell);
        if collided_first {
            self.seen_overflow.entry(key).or_default().push(doc_id);
        } else {
            self.seen_in_dir.insert(key, doc_id);
        }
        true
    }

    /// 便捷入口：传完整路径（供快照恢复与测试使用）。
    #[cfg(test)]
    pub fn push_path(&mut self, full_path: &str, kind: u32, size: u64, mtime: i64) -> bool {
        let (dir, name) = split_parent_name(full_path);
        if name.is_empty() {
            return false;
        }
        let parent_id = self.intern_dir(dir);
        self.push_in_dir(parent_id, name, kind, size, mtime)
    }

    /// 完成构建：丢弃临时去重表，O(N) 计数排序建出 CSR 目录索引，
    /// 并对每个目录内的 `doc_id` 按原始文件名排序（供 `find_by_path` / 重扫做 O(log K) 二分查找）。
    pub fn finish(mut self) -> IndexStore {
        drop(self.seen_in_dir);
        drop(self.seen_overflow);
        drop(self.name_by_hash);
        drop(self.name_overflow);
        drop(self.first_orig_off);
        drop(self.lower_scratch);
        let dir_count = self.dirs.len();
        let entry_count = self.entries.len();

        let mut counts = vec![0u32; dir_count];
        for e in &self.entries {
            counts[e.parent_id as usize] += 1;
        }
        let mut dir_offsets = Vec::with_capacity(dir_count + 1);
        let mut acc = 0u32;
        dir_offsets.push(0);
        for &c in &counts {
            acc += c;
            dir_offsets.push(acc);
        }
        let mut dir_docs = vec![0u32; entry_count];
        let mut write_pos = dir_offsets[..dir_count].to_vec();
        for (doc_id, e) in self.entries.iter().enumerate() {
            let d = e.parent_id as usize;
            dir_docs[write_pos[d] as usize] = doc_id as u32;
            write_pos[d] += 1;
        }

        // 按文件名对每个目录切片排序：零额外内存，彻底消除平铺大目录的 O(N²) 线性查找。
        for d in 0..dir_count {
            let start = dir_offsets[d] as usize;
            let end = dir_offsets[d + 1] as usize;
            if end - start > 1 {
                let entries = &self.entries;
                let unique_names = &self.unique_names;
                let lower_arena = &self.lower_arena;
                let orig_arena = &self.orig_arena;
                dir_docs[start..end].sort_unstable_by(|&a, &b| {
                    let sa = entry_name_slice(
                        &entries[a as usize],
                        unique_names,
                        lower_arena,
                        orig_arena,
                    );
                    let sb = entry_name_slice(
                        &entries[b as usize],
                        unique_names,
                        lower_arena,
                        orig_arena,
                    );
                    sa.cmp(sb)
                });
            }
        }

        if self.dropped_overlong > 0 {
            crate::log_warn!(
                "index builder dropped {} entries with name > 65535 bytes",
                self.dropped_overlong
            );
        }

        self.dirs.shrink_to_fit();
        self.dir_by_path.shrink_to_fit();
        self.unique_names.shrink_to_fit();
        self.lower_arena.shrink_to_fit();
        self.orig_arena.shrink_to_fit();
        self.pinyin_arena.shrink_to_fit();
        self.entries.shrink_to_fit();
        self.metas.shrink_to_fit();

        let dir_metas: Vec<DirMeta> = self
            .dir_metas
            .into_iter()
            .map(|(m, c)| DirMeta::new(m, c))
            .collect();

        IndexStore {
            dirs: self.dirs,
            dir_metas,
            saved_at_sec: 0,
            config_matches_snapshot: false,
            dir_by_path: self.dir_by_path,
            dir_offsets,
            dir_docs,
            unique_names: self.unique_names,
            lower_arena: self.lower_arena,
            orig_arena: self.orig_arena,
            pinyin_arena: self.pinyin_arena,
            entries: self.entries,
            metas: self.metas,
        }
    }
}

#[inline]
fn unique_name_slice<'a>(u: &UniqueName, lower_arena: &'a [u8]) -> &'a [u8] {
    let s = u.lower_off as usize;
    &lower_arena[s..s + u.name_len as usize]
}

#[inline]
fn entry_name_slice<'a>(
    e: &CompactEntry,
    unique_names: &[UniqueName],
    lower_arena: &'a [u8],
    orig_arena: &'a [u8],
) -> &'a [u8] {
    if e.orig_off == u32::MAX {
        unique_name_slice(&unique_names[e.name_id as usize], lower_arena)
    } else {
        let s = e.orig_off as usize;
        &orig_arena[s..s + e.name_len as usize]
    }
}

#[inline]
fn hash_bytes(bytes: &[u8]) -> u64 {
    use std::hash::Hasher;
    let mut h = rustc_hash::FxHasher::default();
    h.write(bytes);
    h.finish()
}

/// 拆分完整路径为 `(parent_dir, file_name)`，兼容 Unix (`/`) 与 Windows (`\`) 路径。
#[inline]
pub fn split_parent_name(path: &str) -> (&str, &str) {
    let bytes = path.as_bytes();
    let mut pos = None;
    for i in (0..bytes.len()).rev() {
        if bytes[i] == b'/' || bytes[i] == b'\\' {
            pos = Some(i);
            break;
        }
    }
    match pos {
        Some(0) => (&path[..1], &path[1..]),
        Some(i) => {
            // Windows 盘符根如 `C:\a.txt`：保留反斜杠 `C:\`。
            if i == 2 && bytes[1] == b':' {
                (&path[..3], &path[3..])
            } else {
                (&path[..i], &path[i + 1..])
            }
        }
        None => ("", path),
    }
}

#[inline]
fn sep_for_dir(dir: &str) -> Option<u8> {
    if dir.is_empty() || dir.ends_with('/') || dir.ends_with('\\') {
        None
    } else if dir.contains('\\') {
        Some(b'\\')
    } else {
        Some(b'/')
    }
}

/// 把父目录与文件名拼回完整路径（与 `split_parent_name` 互逆）。
#[inline]
pub fn join_dir_name(dir: &str, name: &str) -> String {
    if dir.is_empty() {
        return name.to_string();
    }
    let sep = sep_for_dir(dir);
    let mut out = String::with_capacity(dir.len() + name.len() + usize::from(sep.is_some()));
    out.push_str(dir);
    if let Some(b) = sep {
        out.push(b as char);
    }
    out.push_str(name);
    out
}

/// 高亮区间使用 UTF-16 码元索引，与 ArkTS 的 String.slice 语义一致。
#[derive(Clone, Debug)]
pub struct MatchRange {
    pub start: usize,
    pub end: usize,
}

/// 最终入选的搜索命中（最多 `limit` 条，默认 ≤ 200）。
/// 只有这 ≤ 200 条才拼出完整 `path` 与 `name`，其余几十万条零分配。
#[derive(Clone, Debug)]
pub struct SearchHit {
    pub name: String,
    pub path: String,
    pub kind: u32,
    pub size: u64,
    pub mtime: i64,
    pub verified: bool,
    pub failed: bool,
    pub ranges: Vec<MatchRange>,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn verified_is_bound_to_generation() {
        let cell = MetaCell::new(1, 2);
        assert!(!cell.is_verified(1), "从未 stat 过，任何代都不算已确认");

        cell.store(100, 200, 3);
        assert!(cell.is_verified(3));
        assert!(!cell.is_verified(4), "换代后自动失效，无需遍历清零");
        assert_eq!(cell.load(), (100, 200));
    }

    #[test]
    fn gen_zero_never_counts_as_verified() {
        let cell = MetaCell::new(0, 0);
        cell.store(1, 1, 0);
        assert!(!cell.is_verified(0));
    }

    #[test]
    fn mark_failed_advances_generation_but_keeps_value() {
        let cell = MetaCell::new(1234, 999);
        assert!(!cell.is_verified(7));

        cell.mark_failed(7);
        assert!(!cell.is_verified(7), "失败不算已确认：值不是本代真值");
        assert!(cell.is_failed(7), "但要记住本代试过，避免每轮重试");
        assert!(cell.is_attempted(7), "attempted = verified || failed");
        assert_eq!(cell.load(), (1234, 999), "失败不清空已有的值");
        assert!(!cell.is_attempted(8), "换代后仍需重新尝试");

        // 新代已 verify 后，旧代的 mark_failed 不得覆盖新代状态。
        cell.store(2000, 1500, 9);
        cell.mark_failed(8);
        assert!(cell.is_verified(9));
        assert!(!cell.is_failed(8));
    }

    #[test]
    fn split_and_join_roundtrip() {
        for p in [
            "/a",
            "/a/b/c.txt",
            "/storage/cloud/100/files/Docs/年度报告.pdf",
            r"D:\Harmony\file-search\a.txt",
            r"C:\root.txt",
        ] {
            let (d, n) = split_parent_name(p);
            assert_eq!(join_dir_name(d, n), p, "roundtrip failed for {p}");
        }
    }

    #[test]
    fn store_dedupes_and_finds_by_path() {
        let mut b = IndexBuilder::with_capacity(4);
        assert!(b.push_path("/a/b/Report.PDF", 1, 10, 20));
        assert!(!b.push_path("/a/b/Report.PDF", 1, 10, 20), "重复路径应被去重");
        assert!(b.push_path("/a/b/lower.txt", 1, 30, 40));
        let store = b.finish();

        assert_eq!(store.len(), 2);
        assert_eq!(store.dir_count(), 1);
        let idx = store.find_by_path("/a/b/Report.PDF").unwrap();
        assert_eq!(store.name(idx), "Report.PDF");
        assert_eq!(store.name_lower(idx), "report.pdf");
        assert_eq!(store.full_path(idx), "/a/b/Report.PDF");
        assert_eq!(store.metas[idx].load(), (10, 20));

        let idx2 = store.find_by_path("/a/b/lower.txt").unwrap();
        assert_eq!(store.entries[idx2].orig_off, u32::MAX, "纯小写共享 arena");
        assert_eq!(store.name(idx2), "lower.txt");
    }
}
