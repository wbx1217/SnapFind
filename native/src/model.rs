use crate::ro_store::{MmapGuard, Pod, RoBytes, RoSlice};
use crate::pinyin::SpellingRef;
use parking_lot::RwLock;
use rustc_hash::FxHashMap;
use std::cmp::Ordering as CmpOrdering;
use std::sync::atomic::{AtomicBool, AtomicI64, AtomicU32, AtomicU64, Ordering};
use std::sync::Arc;

/// 把 `u64` 扫描代压到 30 位非零整数，最高两位分别留给 failed 与 inherited 标记。
/// - `0`：未确认哨兵；
/// - `INHERITED_BIT`（`gen == 0` 时）：从快照恢复的已校验历史条目（`is_verified` 仍为 false，`is_ever_verified` 为 true）；
/// - `pack_gen(gen) | INHERITED_BIT`：本代经目录 `dir_mtime` 剪枝可信继承（对排序/筛选/Treemap 有效，视口水合仍会实时升级）；
/// - `pack_gen(gen)`：本代经真实 `statx`/`fstatat` 或水合确认（live-verified）；
/// - `pack_gen(gen) | FAILED_BIT`：本代 stat 失败。
const SEQ_MASK: u32 = 0x0000_00FF;
const SEQ_WRITE_BIT: u32 = 0x0000_0001;
const GEN_SHIFT: u32 = 8;
const GEN_RAW_MASK: u32 = 0x003F_FFFF;
const GEN_FIELD_MASK: u32 = GEN_RAW_MASK << GEN_SHIFT;
const STATE_MASK: u32 = !SEQ_MASK;
const INHERITED_BIT: u32 = 0x4000_0000;
const FAILED_BIT: u32 = 0x8000_0000;

#[inline]
fn pack_gen(gen: u64) -> u32 {
    if gen == 0 {
        return 0;
    }
    let lo = (gen as u32) & GEN_RAW_MASK;
    let non_zero = if lo == 0 { 1 } else { lo };
    non_zero << GEN_SHIFT
}

#[inline]
fn clamp_mtime_u32(mtime: i64) -> u32 {
    if mtime <= 0 {
        0
    } else if mtime >= i64::from(u32::MAX) {
        u32::MAX
    } else {
        mtime as u32
    }
}

/// 16 字节紧致元数据格：`size`（8B）+ `mtime`（4B，覆盖 1970~2106 年）+ `word`（4B，合一 seqlock 与状态位）。
///
/// 相比 24B 方案：120 万条直降 **9.6 MB**，且 4 条严格塞满一条 64B CPU 缓存行。
#[derive(Debug)]
pub struct MetaCell {
    size: AtomicU64,
    mtime: AtomicU32,
    /// `[FAILED:1][INHERITED:1][GEN:22][SEQ:8]`：保证 `verified`/`failed` 互斥且 `(size, mtime)` 无撕裂读。
    word: AtomicU32,
}

const _: () = assert!(std::mem::size_of::<MetaCell>() == 16);

impl MetaCell {
    /// 新建。`state = 0` 表示从未确认过。
    pub fn new(size: u64, mtime: i64) -> Self {
        Self {
            size: AtomicU64::new(size),
            mtime: AtomicU32::new(clamp_mtime_u32(mtime)),
            word: AtomicU32::new(0),
        }
    }

    /// 从快照恢复：若快照记录该条曾校验过，置 `INHERITED_BIT`（`gen == 0`，
    /// 因此 `is_verified(any_gen)` 仍为 false，但 `is_ever_verified()` 为 true 供增量扫描剪枝判定）。
    pub fn new_restored(size: u64, mtime: i64, ever_verified: bool) -> Self {
        Self {
            size: AtomicU64::new(size),
            mtime: AtomicU32::new(clamp_mtime_u32(mtime)),
            word: AtomicU32::new(if ever_verified { INHERITED_BIT } else { 0 }),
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
            mtime: AtomicU32::new(clamp_mtime_u32(mtime)),
            word: AtomicU32::new(st),
        }
    }

    /// 原子写入：通过 `word` 低 8 位 seqlock 串行化同格极罕见的并发写（校准与水合撞同文件），
    /// 保证读者看到的 `(size, mtime)` 始终成对一致，且写入后 `state` 为 verified。
    pub fn store(&self, size: u64, mtime: i64, gen: u64) {
        let mut cur = self.word.load(Ordering::Relaxed);
        let locked = loop {
            if (cur & SEQ_WRITE_BIT) != 0 {
                std::hint::spin_loop();
                cur = self.word.load(Ordering::Relaxed);
                continue;
            }
            let next_seq = (cur.wrapping_add(1)) & SEQ_MASK;
            let writing = (cur & STATE_MASK) | next_seq;
            match self.word.compare_exchange_weak(
                cur,
                writing,
                Ordering::AcqRel,
                Ordering::Relaxed,
            ) {
                Ok(_) => break writing,
                Err(next) => cur = next,
            }
        };
        std::sync::atomic::fence(Ordering::Release);
        self.size.store(size, Ordering::Relaxed);
        self.mtime.store(clamp_mtime_u32(mtime), Ordering::Relaxed);
        let done_seq = (locked.wrapping_add(1)) & SEQ_MASK;
        self.word.store(pack_gen(gen) | done_seq, Ordering::Release);
    }

    /// 标记「本轮已尝试过，但 stat 失败」，保留原有 size/mtime 不清零。
    /// 若同一代次已被并发路径成功 verify，或已被更新代次处理过，则不覆盖为旧代 failed。
    pub fn mark_failed(&self, gen: u64) {
        let g = pack_gen(gen);
        if g == 0 {
            return;
        }
        let failed = g | FAILED_BIT;
        let mut cur = self.word.load(Ordering::Acquire);
        loop {
            if (cur & SEQ_WRITE_BIT) != 0 {
                std::hint::spin_loop();
                cur = self.word.load(Ordering::Acquire);
                continue;
            }
            let cur_state = cur & STATE_MASK;
            if cur_state == g {
                return;
            }
            let cur_gen = cur & GEN_FIELD_MASK;
            if cur_gen > g {
                return;
            }
            let next_word = failed | (cur & SEQ_MASK);
            match self.word.compare_exchange_weak(
                cur,
                next_word,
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
            let w1 = self.word.load(Ordering::Acquire);
            if (w1 & SEQ_WRITE_BIT) != 0 {
                std::hint::spin_loop();
                continue;
            }
            let size = self.size.load(Ordering::Relaxed);
            let mtime = i64::from(self.mtime.load(Ordering::Relaxed));
            std::sync::atomic::fence(Ordering::Acquire);
            let w2 = self.word.load(Ordering::Relaxed);
            if (w1 & SEQ_MASK) == (w2 & SEQ_MASK) && (w2 & SEQ_WRITE_BIT) == 0 {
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
        let s = self.word.load(Ordering::Acquire) & STATE_MASK;
        s == g || s == (g | INHERITED_BIT)
    }

    /// 该条在本代是否已经过真实磁盘 `stat` 确认（不含继承态）。
    #[inline]
    pub fn is_live_verified(&self, gen: u64) -> bool {
        let g = pack_gen(gen);
        g != 0 && (self.word.load(Ordering::Acquire) & STATE_MASK) == g
    }

    /// 该条是否曾在任意代被成功确认过（供 Snapshot V3 落盘与下次增量剪枝判定）。
    #[inline]
    pub fn is_ever_verified(&self) -> bool {
        let s = self.word.load(Ordering::Acquire) & STATE_MASK;
        (s & FAILED_BIT) == 0 && ((s & GEN_FIELD_MASK) != 0 || (s & INHERITED_BIT) != 0)
    }

    /// 本代是否已尝试过 stat 但失败。
    #[inline]
    pub fn is_failed(&self, gen: u64) -> bool {
        let g = pack_gen(gen);
        g != 0 && (self.word.load(Ordering::Acquire) & STATE_MASK) == (g | FAILED_BIT)
    }

    /// 本代是否已处理过（实测校验、继承或失败都算）。
    #[inline]
    pub fn is_attempted(&self, gen: u64) -> bool {
        let g = pack_gen(gen);
        g != 0 && (self.word.load(Ordering::Acquire) & GEN_FIELD_MASK) == g
    }

    /// 本代是否已真实触盘尝试过（实测校验或失败；继承态返回 false，让视口水合实时升级）。
    #[inline]
    pub fn is_live_attempted(&self, gen: u64) -> bool {
        let g = pack_gen(gen);
        if g == 0 {
            return false;
        }
        let s = self.word.load(Ordering::Acquire) & STATE_MASK;
        s == g || s == (g | FAILED_BIT)
    }
}

/// V5 `.meta` 只读映射标志位：条目曾被成功校验过。
pub const META_FLAG_EVER_VERIFIED: u8 = 1 << 0;
/// V5 `.meta` 只读映射标志位：条目本代 stat 失败。
pub const META_FLAG_FAILED: u8 = 1 << 1;
/// V5 `.meta` 只读映射标志位：条目在本代经真实磁盘 stat 确认（不含继承态）。
pub const META_FLAG_LIVE_VERIFIED: u8 = 1 << 2;
/// V5 `.meta` 只读映射标志位：条目在本代经目录剪枝可信继承（视口水合仍需实时升级）。
pub const META_FLAG_INHERITED: u8 = 1 << 3;

/// 运行期水合对只读 `Mapped` 元数据的轻量覆盖记录。
#[derive(Clone, Copy, Debug)]
struct PatchedMeta {
    size: u64,
    mtime: u32,
    /// 与 `MetaCell` 状态位同口径：`[FAILED:1][INHERITED:1][GEN:22][0:8]`
    state: u32,
}

/// V5 只读零拷贝元数据后端（4B `sizes_u32` + 有序大文件溢出表 + 4B `mtimes_u32` + 1B `flags`），
/// 配合常态为空的 `MetaPatch` 运行期补丁层支持 `hydratePaths` 实时写回。
struct MappedMeta {
    guard: Arc<MmapGuard>,
    sizes: RoSlice<u32>,
    mtimes: RoSlice<u32>,
    flags: RoBytes,
    big_ids: RoSlice<u32>,
    big_sizes: RoSlice<u64>,
    /// 落盘校准完成时的代次（冷启动恢复为 0，热切换为校准完成代次）。
    base_gen: u64,
    /// 原子快路径标志：常态为 false，读路径零锁直达只读 mmap。
    has_patch: AtomicBool,
    patches: RwLock<FxHashMap<u32, PatchedMeta>>,
}

impl MappedMeta {
    #[inline]
    fn base_size(&self, idx: usize) -> u64 {
        let raw = self.sizes.get(idx).copied().unwrap_or(0);
        if raw != u32::MAX {
            u64::from(raw)
        } else {
            let id = idx as u32;
            match self.big_ids.binary_search(&id) {
                Ok(pos) => self.big_sizes.get(pos).copied().unwrap_or(u64::from(u32::MAX)),
                Err(_) => u64::from(u32::MAX),
            }
        }
    }

    #[inline]
    fn base_mtime(&self, idx: usize) -> i64 {
        i64::from(self.mtimes.get(idx).copied().unwrap_or(0))
    }

    #[inline]
    fn base_flags(&self, idx: usize) -> u8 {
        self.flags.get(idx).copied().unwrap_or(0)
    }

    #[inline]
    fn get_patch(&self, idx: usize) -> Option<PatchedMeta> {
        if !self.has_patch.load(Ordering::Acquire) {
            return None;
        }
        self.patches.read().get(&(idx as u32)).copied()
    }
}

enum MetaBackend {
    Mutable(Vec<MetaCell>),
    Mapped(MappedMeta),
}

/// 统一条目元数据双态存储：
/// - 扫描与阶段二校准期为 `Mutable(Vec<MetaCell>)`（无锁并发写）；
/// - 校准完成落盘或冷启动恢复后为 `Mapped(MappedMeta)`（0 匿名堆 + 仅存水合热补丁）。
pub struct MetaStore {
    backend: MetaBackend,
    /// 单调写入序号：每次 `store` / `mark_failed` 递增，供 `swap_mapped_meta` 检测并发水合写入。
    write_seq: AtomicU64,
}

impl MetaStore {
    pub fn empty() -> Self {
        Self {
            backend: MetaBackend::Mutable(Vec::new()),
            write_seq: AtomicU64::new(0),
        }
    }

    pub fn from_mutable(mut cells: Vec<MetaCell>) -> Self {
        cells.shrink_to_fit();
        Self {
            backend: MetaBackend::Mutable(cells),
            write_seq: AtomicU64::new(0),
        }
    }

    #[allow(clippy::too_many_arguments)]
    pub(crate) fn from_mapped(
        guard: Arc<MmapGuard>,
        sizes: RoSlice<u32>,
        mtimes: RoSlice<u32>,
        flags: RoBytes,
        big_ids: RoSlice<u32>,
        big_sizes: RoSlice<u64>,
        base_gen: u64,
    ) -> Self {
        Self {
            backend: MetaBackend::Mapped(MappedMeta {
                guard,
                sizes,
                mtimes,
                flags,
                big_ids,
                big_sizes,
                base_gen,
                has_patch: AtomicBool::new(false),
                patches: RwLock::new(FxHashMap::default()),
            }),
            write_seq: AtomicU64::new(0),
        }
    }

    #[inline]
    pub fn write_seq(&self) -> u64 {
        self.write_seq.load(Ordering::Acquire)
    }

    #[inline]
    pub fn len(&self) -> usize {
        match &self.backend {
            MetaBackend::Mutable(v) => v.len(),
            MetaBackend::Mapped(m) => m.sizes.len(),
        }
    }

    #[inline]
    pub fn is_mapped(&self) -> bool {
        matches!(self.backend, MetaBackend::Mapped(_))
    }

    #[inline]
    pub(crate) fn mmap_guard_cloned(&self) -> Option<Arc<MmapGuard>> {
        match &self.backend {
            MetaBackend::Mutable(_) => None,
            MetaBackend::Mapped(m) => Some(Arc::clone(&m.guard)),
        }
    }

    #[inline]
    pub fn has_patches(&self) -> bool {
        match &self.backend {
            MetaBackend::Mutable(_) => false,
            MetaBackend::Mapped(m) => m.has_patch.load(Ordering::Acquire),
        }
    }

    pub fn trim_memory(&self) {
        if let MetaBackend::Mapped(m) = &self.backend {
            m.guard.advise_dontneed();
        }
    }

    #[cfg(test)]
    pub fn heap_bytes(&self) -> usize {
        match &self.backend {
            MetaBackend::Mutable(v) => v.capacity() * std::mem::size_of::<MetaCell>(),
            MetaBackend::Mapped(m) => {
                if !m.has_patch.load(Ordering::Acquire) {
                    0
                } else {
                    m.patches.read().capacity()
                        * (std::mem::size_of::<u32>() + std::mem::size_of::<PatchedMeta>())
                }
            }
        }
    }

    #[inline]
    pub fn load(&self, idx: usize) -> (u64, i64) {
        match &self.backend {
            MetaBackend::Mutable(v) => v.get(idx).map_or((0, 0), MetaCell::load),
            MetaBackend::Mapped(m) => {
                if let Some(p) = m.get_patch(idx) {
                    return (p.size, i64::from(p.mtime));
                }
                (m.base_size(idx), m.base_mtime(idx))
            }
        }
    }

    /// 仅读取文件大小（单列懒读：在 `Mapped` 态不触碰 `mtimes_u32` 只读页）。
    #[inline]
    pub fn load_size(&self, idx: usize) -> u64 {
        match &self.backend {
            MetaBackend::Mutable(v) => v.get(idx).map_or(0, |c| c.load().0),
            MetaBackend::Mapped(m) => {
                if let Some(p) = m.get_patch(idx) {
                    return p.size;
                }
                m.base_size(idx)
            }
        }
    }

    /// 仅读取修改时间（单列懒读：默认按时间排序在 `Mapped` 态不触碰 `sizes_u32` / 大文件溢出表）。
    #[inline]
    pub fn load_mtime(&self, idx: usize) -> i64 {
        match &self.backend {
            MetaBackend::Mutable(v) => v.get(idx).map_or(0, |c| c.load().1),
            MetaBackend::Mapped(m) => {
                if let Some(p) = m.get_patch(idx) {
                    return i64::from(p.mtime);
                }
                m.base_mtime(idx)
            }
        }
    }

    #[inline]
    pub fn is_verified(&self, idx: usize, gen: u64) -> bool {
        match &self.backend {
            MetaBackend::Mutable(v) => v.get(idx).is_some_and(|c| c.is_verified(gen)),
            MetaBackend::Mapped(m) => {
                let g = pack_gen(gen);
                if g == 0 {
                    return false;
                }
                if let Some(p) = m.get_patch(idx) {
                    return p.state == g || p.state == (g | INHERITED_BIT);
                }
                if m.base_gen != 0 && pack_gen(m.base_gen) == g {
                    let f = m.base_flags(idx);
                    return (f & (META_FLAG_LIVE_VERIFIED | META_FLAG_INHERITED)) != 0
                        && (f & META_FLAG_FAILED) == 0;
                }
                false
            }
        }
    }

    #[inline]
    pub fn is_live_verified(&self, idx: usize, gen: u64) -> bool {
        match &self.backend {
            MetaBackend::Mutable(v) => v.get(idx).is_some_and(|c| c.is_live_verified(gen)),
            MetaBackend::Mapped(m) => {
                let g = pack_gen(gen);
                if g == 0 {
                    return false;
                }
                if let Some(p) = m.get_patch(idx) {
                    return p.state == g;
                }
                if m.base_gen != 0 && pack_gen(m.base_gen) == g {
                    let f = m.base_flags(idx);
                    return (f & META_FLAG_LIVE_VERIFIED) != 0 && (f & META_FLAG_FAILED) == 0;
                }
                false
            }
        }
    }

    #[inline]
    pub fn is_ever_verified(&self, idx: usize) -> bool {
        match &self.backend {
            MetaBackend::Mutable(v) => v.get(idx).is_some_and(MetaCell::is_ever_verified),
            MetaBackend::Mapped(m) => {
                if let Some(p) = m.get_patch(idx) {
                    return (p.state & FAILED_BIT) == 0
                        && ((p.state & GEN_FIELD_MASK) != 0 || (p.state & INHERITED_BIT) != 0);
                }
                let f = m.base_flags(idx);
                (f & META_FLAG_EVER_VERIFIED) != 0 && (f & META_FLAG_FAILED) == 0
            }
        }
    }

    #[inline]
    pub fn is_failed(&self, idx: usize, gen: u64) -> bool {
        match &self.backend {
            MetaBackend::Mutable(v) => v.get(idx).is_some_and(|c| c.is_failed(gen)),
            MetaBackend::Mapped(m) => {
                let g = pack_gen(gen);
                if g == 0 {
                    return false;
                }
                if let Some(p) = m.get_patch(idx) {
                    return p.state == (g | FAILED_BIT);
                }
                if m.base_gen != 0 && pack_gen(m.base_gen) == g {
                    return (m.base_flags(idx) & META_FLAG_FAILED) != 0;
                }
                false
            }
        }
    }

    #[inline]
    pub fn is_attempted(&self, idx: usize, gen: u64) -> bool {
        match &self.backend {
            MetaBackend::Mutable(v) => v.get(idx).is_some_and(|c| c.is_attempted(gen)),
            MetaBackend::Mapped(m) => {
                let g = pack_gen(gen);
                if g == 0 {
                    return false;
                }
                if let Some(p) = m.get_patch(idx) {
                    return (p.state & GEN_FIELD_MASK) == g;
                }
                m.base_gen != 0
                    && pack_gen(m.base_gen) == g
                    && (m.base_flags(idx)
                        & (META_FLAG_LIVE_VERIFIED | META_FLAG_INHERITED | META_FLAG_FAILED))
                        != 0
            }
        }
    }

    #[inline]
    pub fn is_live_attempted(&self, idx: usize, gen: u64) -> bool {
        match &self.backend {
            MetaBackend::Mutable(v) => v.get(idx).is_some_and(|c| c.is_live_attempted(gen)),
            MetaBackend::Mapped(m) => {
                let g = pack_gen(gen);
                if g == 0 {
                    return false;
                }
                if let Some(p) = m.get_patch(idx) {
                    return p.state == g || p.state == (g | FAILED_BIT);
                }
                m.base_gen != 0
                    && pack_gen(m.base_gen) == g
                    && (m.base_flags(idx) & (META_FLAG_LIVE_VERIFIED | META_FLAG_FAILED)) != 0
            }
        }
    }

    #[inline]
    pub fn store(&self, idx: usize, size: u64, mtime: i64, gen: u64) {
        match &self.backend {
            MetaBackend::Mutable(v) => {
                if let Some(cell) = v.get(idx) {
                    cell.store(size, mtime, gen);
                    self.write_seq.fetch_add(1, Ordering::Release);
                }
            }
            MetaBackend::Mapped(m) => {
                if idx >= m.sizes.len() {
                    return;
                }
                let mut patches = m.patches.write();
                patches.insert(
                    idx as u32,
                    PatchedMeta {
                        size,
                        mtime: clamp_mtime_u32(mtime),
                        state: pack_gen(gen),
                    },
                );
                m.has_patch.store(true, Ordering::Release);
                self.write_seq.fetch_add(1, Ordering::Release);
            }
        }
    }

    #[inline]
    pub fn mark_failed(&self, idx: usize, gen: u64) {
        match &self.backend {
            MetaBackend::Mutable(v) => {
                if let Some(cell) = v.get(idx) {
                    cell.mark_failed(gen);
                    self.write_seq.fetch_add(1, Ordering::Release);
                }
            }
            MetaBackend::Mapped(m) => {
                let g = pack_gen(gen);
                if g == 0 || idx >= m.sizes.len() {
                    return;
                }
                let mut patches = m.patches.write();
                let (prev_size, prev_mtime) = if let Some(existing) = patches.get(&(idx as u32)) {
                    if existing.state == g || (existing.state & GEN_FIELD_MASK) > g {
                        return;
                    }
                    (existing.size, existing.mtime)
                } else {
                    if m.base_gen != 0 {
                        let bg = pack_gen(m.base_gen);
                        let bf = m.base_flags(idx);
                        if bg > g
                            || (bg == g
                                && (bf & META_FLAG_LIVE_VERIFIED) != 0
                                && (bf & META_FLAG_FAILED) == 0)
                        {
                            return;
                        }
                    }
                    (m.base_size(idx), clamp_mtime_u32(m.base_mtime(idx)))
                };
                patches.insert(
                    idx as u32,
                    PatchedMeta {
                        size: prev_size,
                        mtime: prev_mtime,
                        state: g | FAILED_BIT,
                    },
                );
                m.has_patch.store(true, Ordering::Release);
                self.write_seq.fetch_add(1, Ordering::Release);
            }
        }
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
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct UniqueName {
    pub lower_off: u32,
    pub char_mask: u32,
    /// 在 `pinyin_arena` 中的起始偏移；`u32::MAX` 表示无拼音拼写（纯 ASCII 或无汉字）。
    pub pinyin_off: u32,
    pub name_len: u16,
    pub _pad: u16,
}

const _: () = assert!(std::mem::size_of::<UniqueName>() == 16);
const _: () = assert!(std::mem::align_of::<UniqueName>() <= 8);
unsafe impl Pod for UniqueName {}

/// 遍历某个唯一名在 `pinyin_arena` 中的所有拼写，零堆分配。
pub struct PinyinSpellings<'a> {
    bytes: &'a [u8],
    pos: usize,
    remaining: u8,
}

impl<'a> PinyinSpellings<'a> {
    #[inline]
    fn empty() -> Self {
        Self {
            bytes: &[],
            pos: 0,
            remaining: 0,
        }
    }
}

impl<'a> Iterator for PinyinSpellings<'a> {
    type Item = SpellingRef<'a>;

    #[inline]
    fn next(&mut self) -> Option<Self::Item> {
        if self.remaining == 0 || self.pos + 2 > self.bytes.len() {
            return None;
        }
        let len = u16::from_le_bytes([self.bytes[self.pos], self.bytes[self.pos + 1]]) as usize;
        let start = self.pos + 2;
        let end = start.checked_add(len)?;
        let text_bytes = self.bytes.get(start..end)?;
        let boundary_start = end;
        let boundary_end = boundary_start
            .checked_add(crate::pinyin::boundary_bitmap_len(len))?;
        let boundaries = self.bytes.get(boundary_start..boundary_end)?;
        self.pos = boundary_end;
        self.remaining -= 1;
        // 安全转换：打开时已校验全部拼写为合法 UTF-8 / ASCII；此处不再使用 unchecked。
        let text = std::str::from_utf8(text_bytes).ok()?;
        Some(SpellingRef { text, boundaries })
    }
}

/// 16 字节紧凑条目：零独立堆分配，4 条塞满一条 64B CPU 缓存行。
///
/// `orig_off == u32::MAX` 表示原始文件名本身就是 ASCII 小写，与 `lower_arena` 共享同一段字节，
/// 省去一半文件名内存。
#[repr(C)]
#[derive(Clone, Copy, Debug)]
pub struct CompactEntry {
    pub parent_id: u32,
    pub name_id: u32,
    pub orig_off: u32,
    pub name_len: u16,
    pub kind: u8,
    pub(crate) _pad: u8,
}

const _: () = assert!(std::mem::size_of::<CompactEntry>() == 16);
const _: () = assert!(std::mem::align_of::<CompactEntry>() <= 8);
unsafe impl Pod for CompactEntry {}

/// 供 V6 只读段落盘使用的 11 段扁平视图。
pub(crate) struct RoSections<'a> {
    pub dir_arena: &'a [u8],
    pub dir_str_offsets: &'a [u32],
    pub dir_sorted_ids: &'a [u32],
    pub dir_offsets: &'a [u32],
    pub dir_docs: &'a [u32],
    pub unique_names: &'a [UniqueName],
    pub lower_arena: &'a [u8],
    pub orig_arena: &'a [u8],
    pub pinyin_arena: &'a [u8],
    pub entries: &'a [CompactEntry],
    pub pinyin_masks: &'a [u32],
}

/// 不可变命名空间（支持 `Owned` 堆内存与 `Mapped` 零拷贝只读 `mmap`）+ 无锁原子元数据存储。
pub struct IndexStore {
    /// 当为 `Some` 时表示 11 个只读段全部零拷贝映射到只读 `mmap` 文件。
    mmap_guard: Option<Arc<MmapGuard>>,
    /// 当前只读命名空间文件代号（0 表示尚未落盘为 V6 `.ro`）。
    ro_id: u64,
    /// 连续存放全部去重父目录路径（UTF-8），零独立堆分配。
    dir_arena: RoBytes,
    /// 每个 `dir_id` 在 `dir_arena` 中的字节偏移（长 `dir_count + 1`）。
    dir_str_offsets: RoSlice<u32>,
    /// 按 `dir_path` 字典序排列的 `dir_id` 索引（4B/目录）。
    dir_sorted_ids: RoSlice<u32>,
    /// 目录级原子时间戳 `(dir_mtime, dir_ctime)`，扫描/校准期持有，落盘完成后释放为 `None` 以省匿名堆。
    dir_metas: Arc<RwLock<Option<Arc<Vec<DirMeta>>>>>,
    /// 若由快照恢复，记录落盘时刻（Unix 秒），供 `racy-git` 2 秒防竞争窗口判定。
    pub saved_at_sec: i64,
    /// 快照配置指纹是否与当前扫描配置一致（不一致时禁用目录剪枝）。
    pub config_matches_snapshot: bool,
    /// CSR 目录→子条目索引：`dir_docs[dir_offsets[d]..dir_offsets[d+1]]` 是目录 `d` 下的全部 `doc_id`。
    dir_offsets: RoSlice<u32>,
    dir_docs: RoSlice<u32>,
    /// 唯一小写名表（16B/唯一名）。
    pub unique_names: RoSlice<UniqueName>,
    /// 连续存放去重后的 ASCII 小写文件名（UTF-8）。
    lower_arena: RoBytes,
    /// 仅存放含大写 ASCII 的原始文件名（UTF-8）。
    orig_arena: RoBytes,
    /// 仅存放含汉字唯一名的拼音拼写块：`[count: u8]([len: u16][bytes][boundary_bitmap])*`（V6 移除头部 4B 掩码）。
    pinyin_arena: RoBytes,
    /// 紧凑条目数组（16B/条）。
    pub entries: RoSlice<CompactEntry>,
    /// V6 独立热冷分离的拼音字符掩码数组（4B/唯一名，纯 ASCII 为 0）；拼音搜索仅扫此 2.4MB 紧凑段即可挡掉 90%+ 中文名。
    pinyin_masks: RoSlice<u32>,
    /// 对应的条目元数据双态存储（校准期为 `Mutable` 堆，落盘后热切换为 0 匿名堆 `Mapped` + `MetaPatch`）。
    pub metas: Arc<MetaStore>,
}

fn build_dir_sorted_ids(dir_arena: &[u8], dir_str_offsets: &[u32]) -> Vec<u32> {
    let n = dir_str_offsets.len().saturating_sub(1);
    let mut ids: Vec<u32> = (0..n as u32).collect();
    ids.sort_unstable_by(|&a, &b| {
        let sa = dir_slice_checked(dir_arena, dir_str_offsets, a).unwrap_or(&[]);
        let sb = dir_slice_checked(dir_arena, dir_str_offsets, b).unwrap_or(&[]);
        sa.cmp(sb)
    });
    ids.shrink_to_fit();
    ids
}

#[inline]
fn dir_slice_checked<'a>(
    dir_arena: &'a [u8],
    dir_str_offsets: &[u32],
    dir_id: u32,
) -> Option<&'a [u8]> {
    let i = dir_id as usize;
    let start = *dir_str_offsets.get(i)? as usize;
    let end = *dir_str_offsets.get(i.checked_add(1)?)? as usize;
    if end < start {
        return None;
    }
    dir_arena.get(start..end)
}

impl IndexStore {
    pub fn empty() -> Self {
        Self {
            mmap_guard: None,
            ro_id: 0,
            dir_arena: RoBytes::empty(),
            dir_str_offsets: RoSlice::from_vec(vec![0]),
            dir_sorted_ids: RoSlice::empty(),
            dir_metas: Arc::new(RwLock::new(Some(Arc::new(Vec::new())))),
            saved_at_sec: 0,
            config_matches_snapshot: false,
            dir_offsets: RoSlice::from_vec(vec![0]),
            dir_docs: RoSlice::empty(),
            unique_names: RoSlice::empty(),
            lower_arena: RoBytes::empty(),
            orig_arena: RoBytes::empty(),
            pinyin_arena: RoBytes::empty(),
            entries: RoSlice::empty(),
            pinyin_masks: RoSlice::empty(),
            metas: Arc::new(MetaStore::empty()),
        }
    }

    #[inline]
    pub fn is_mapped(&self) -> bool {
        self.mmap_guard.is_some()
    }

    #[inline]
    pub fn ro_id(&self) -> u64 {
        self.ro_id
    }

    #[inline]
    pub(crate) fn mmap_guard_cloned(&self) -> Option<Arc<MmapGuard>> {
        self.mmap_guard.as_ref().map(Arc::clone)
    }

    #[cfg(test)]
    #[inline]
    pub(crate) fn mmap_guard(&self) -> Option<&Arc<MmapGuard>> {
        self.mmap_guard.as_ref()
    }

    /// 托盘闲置/退后台时主动通知 OS 回收只读 `.ro` 与 `.meta` 干净文件页。
    pub fn trim_memory(&self) {
        if let Some(guard) = &self.mmap_guard {
            guard.advise_dontneed();
        }
        self.metas.trim_memory();
    }

    #[inline]
    pub fn is_meta_mapped(&self) -> bool {
        self.metas.is_mapped()
    }

    #[inline]
    pub fn has_dir_metas(&self) -> bool {
        self.dir_metas.read().is_some()
    }

    /// 供 `Owned -> Mapped` 热切换共享同一份 `dir_metas` 槽与 `metas`。
    #[inline]
    pub(crate) fn share_metas(
        &self,
    ) -> (Arc<RwLock<Option<Arc<Vec<DirMeta>>>>>, Arc<MetaStore>) {
        (Arc::clone(&self.dir_metas), Arc::clone(&self.metas))
    }

    /// 零拷贝共享当前 `.ro` 映射段，仅将 `metas` 原子切换为只读 `Mapped` 并按需释放 `dir_metas`。
    pub(crate) fn with_mapped_meta(&self, new_metas: Arc<MetaStore>, release_dir_metas: bool) -> Self {
        let next_dir_metas = if release_dir_metas {
            Arc::new(RwLock::new(None))
        } else {
            Arc::clone(&self.dir_metas)
        };
        Self {
            mmap_guard: self.mmap_guard.as_ref().map(Arc::clone),
            ro_id: self.ro_id,
            dir_arena: self.dir_arena.clone(),
            dir_str_offsets: self.dir_str_offsets.clone(),
            dir_sorted_ids: self.dir_sorted_ids.clone(),
            dir_metas: next_dir_metas,
            saved_at_sec: self.saved_at_sec,
            config_matches_snapshot: self.config_matches_snapshot,
            dir_offsets: self.dir_offsets.clone(),
            dir_docs: self.dir_docs.clone(),
            unique_names: self.unique_names.clone(),
            lower_arena: self.lower_arena.clone(),
            orig_arena: self.orig_arena.clone(),
            pinyin_arena: self.pinyin_arena.clone(),
            entries: self.entries.clone(),
            pinyin_masks: self.pinyin_masks.clone(),
            metas: new_metas,
        }
    }

    /// 显式释放常驻索引的 `dir_metas` 匿名堆（零拷贝探针短路后回收冷启动读入的目录时间戳表）。
    pub fn release_dir_metas(&self) {
        *self.dir_metas.write() = None;
    }

    #[inline]
    pub(crate) fn ro_sections(&self) -> RoSections<'_> {
        RoSections {
            dir_arena: self.dir_arena.as_slice(),
            dir_str_offsets: self.dir_str_offsets.as_slice(),
            dir_sorted_ids: self.dir_sorted_ids.as_slice(),
            dir_offsets: self.dir_offsets.as_slice(),
            dir_docs: self.dir_docs.as_slice(),
            unique_names: self.unique_names.as_slice(),
            lower_arena: self.lower_arena.as_slice(),
            orig_arena: self.orig_arena.as_slice(),
            pinyin_arena: self.pinyin_arena.as_slice(),
            entries: self.entries.as_slice(),
            pinyin_masks: self.pinyin_masks.as_slice(),
        }
    }

    /// 供 V6 只读 `mmap` 加载或 `Owned -> Mapped` 热切换直接组装零拷贝 `IndexStore`。
    #[allow(clippy::too_many_arguments)]
    pub(crate) fn from_mapped_v4(
        mmap_guard: Arc<MmapGuard>,
        ro_id: u64,
        dir_arena: RoBytes,
        dir_str_offsets: RoSlice<u32>,
        dir_sorted_ids: RoSlice<u32>,
        dir_offsets: RoSlice<u32>,
        dir_docs: RoSlice<u32>,
        unique_names: RoSlice<UniqueName>,
        lower_arena: RoBytes,
        orig_arena: RoBytes,
        pinyin_arena: RoBytes,
        entries: RoSlice<CompactEntry>,
        pinyin_masks: RoSlice<u32>,
        dir_metas: Arc<RwLock<Option<Arc<Vec<DirMeta>>>>>,
        metas: Arc<MetaStore>,
        saved_at_sec: i64,
        config_matches_snapshot: bool,
    ) -> Self {
        Self {
            mmap_guard: Some(mmap_guard),
            ro_id,
            dir_arena,
            dir_str_offsets,
            dir_sorted_ids,
            dir_metas,
            saved_at_sec,
            config_matches_snapshot,
            dir_offsets,
            dir_docs,
            unique_names,
            lower_arena,
            orig_arena,
            pinyin_arena,
            entries,
            pinyin_masks,
            metas,
        }
    }

    #[inline]
    pub fn dir_meta(&self, dir_id: u32) -> (i64, i64) {
        self.dir_metas
            .read()
            .as_ref()
            .and_then(|v| v.get(dir_id as usize))
            .map_or((0, 0), DirMeta::load)
    }

    #[inline]
    pub fn set_dir_meta(&self, dir_id: u32, mtime: i64, ctime: i64) {
        if let Some(v) = self.dir_metas.read().as_ref() {
            if let Some(dm) = v.get(dir_id as usize) {
                dm.store(mtime, ctime);
            }
        }
    }

    /// 判断目录 `dir_id` 下全部非文件夹直属条目是否都曾被校验过。
    pub fn dir_all_files_ever_verified(&self, dir_id: u32) -> bool {
        let docs = self.docs_in_dir(dir_id);
        for &doc_id in docs {
            let idx = doc_id as usize;
            let Some(entry) = self.entries.get(idx) else {
                continue;
            };
            if u32::from(entry.kind) == crate::file_kind::KIND_FOLDER {
                continue;
            }
            if !self.metas.is_ever_verified(idx) {
                return false;
            }
        }
        true
    }

    /// 供旧测试读取只读 arena。
    #[cfg(test)]
    #[inline]
    pub(crate) fn arenas(&self) -> (&[u8], &[u8], &[u8]) {
        (&self.lower_arena, &self.orig_arena, &self.pinyin_arena)
    }

    /// 供旧测试/Owned 路径直接组装 `IndexStore`。
    #[allow(clippy::too_many_arguments, dead_code)]
    pub(crate) fn from_snapshot_v3(
        dir_arena: Vec<u8>,
        dir_str_offsets: Vec<u32>,
        mut dir_metas: Vec<DirMeta>,
        dir_offsets: Vec<u32>,
        dir_docs: Vec<u32>,
        unique_names: Vec<UniqueName>,
        lower_arena: Vec<u8>,
        orig_arena: Vec<u8>,
        pinyin_arena: Vec<u8>,
        entries: Vec<CompactEntry>,
        mut metas: Vec<MetaCell>,
        saved_at_sec: i64,
        config_matches_snapshot: bool,
    ) -> Self {
        dir_metas.shrink_to_fit();
        metas.shrink_to_fit();
        let unique_names_len = unique_names.len();
        let dir_sorted_ids = build_dir_sorted_ids(&dir_arena, &dir_str_offsets);
        Self {
            mmap_guard: None,
            ro_id: 0,
            dir_arena: RoBytes::from_vec(dir_arena),
            dir_str_offsets: RoSlice::from_vec(dir_str_offsets),
            dir_sorted_ids: RoSlice::from_vec(dir_sorted_ids),
            dir_metas: Arc::new(RwLock::new(Some(Arc::new(dir_metas)))),
            saved_at_sec,
            config_matches_snapshot,
            dir_offsets: RoSlice::from_vec(dir_offsets),
            dir_docs: RoSlice::from_vec(dir_docs),
            unique_names: RoSlice::from_vec(unique_names),
            lower_arena: RoBytes::from_vec(lower_arena),
            orig_arena: RoBytes::from_vec(orig_arena),
            pinyin_arena: RoBytes::from_vec(pinyin_arena),
            entries: RoSlice::from_vec(entries),
            pinyin_masks: RoSlice::from_vec(vec![0u32; unique_names_len]),
            metas: Arc::new(MetaStore::from_mutable(metas)),
        }
    }

    #[inline]
    pub fn unique_name_count(&self) -> usize {
        self.unique_names.len()
    }

    /// 返回唯一名的小写原始字节切片（零重复 UTF-8 校验，供热路径 `TokenMatcher` 使用）。
    #[inline]
    pub fn unique_name_lower_bytes(&self, name_id: u32) -> &[u8] {
        let Some(u) = self.unique_names.get(name_id as usize) else {
            return &[];
        };
        let start = u.lower_off as usize;
        let Some(end) = start.checked_add(u.name_len as usize) else {
            return &[];
        };
        self.lower_arena.get(start..end).unwrap_or(&[])
    }

    #[inline]
    pub fn unique_name_lower(&self, name_id: u32) -> &str {
        let bytes = self.unique_name_lower_bytes(name_id);
        // 打开时已逐条校验 UTF-8；此处仍用安全转换，杜绝 unchecked 构造非法 &str。
        std::str::from_utf8(bytes).unwrap_or("")
    }

    #[inline]
    pub fn unique_name_mask(&self, name_id: u32) -> u32 {
        self.unique_names
            .get(name_id as usize)
            .map_or(0, |u| u.char_mask)
    }

    #[inline]
    pub fn unique_name_pinyin_mask(&self, name_id: u32) -> u32 {
        self.pinyin_masks.get(name_id as usize).copied().unwrap_or(0)
    }

    #[inline]
    pub fn unique_name_spellings(&self, name_id: u32) -> PinyinSpellings<'_> {
        let Some(u) = self.unique_names.get(name_id as usize) else {
            return PinyinSpellings::empty();
        };
        let off = u.pinyin_off;
        if off == u32::MAX {
            return PinyinSpellings::empty();
        }
        let Some(rest) = self.pinyin_arena.get(off as usize..) else {
            return PinyinSpellings::empty();
        };
        let Some(&count) = rest.first() else {
            return PinyinSpellings::empty();
        };
        let Some(bytes) = rest.get(1..) else {
            return PinyinSpellings::empty();
        };
        PinyinSpellings {
            bytes,
            pos: 0,
            remaining: count,
        }
    }

    /// 估算 `IndexStore` 核心向量/字节池占用的 Rust 堆内存（`Mapped` 态下只读段与已释放段均为 0）。
    #[cfg(test)]
    pub fn approx_heap_bytes(&self) -> usize {
        let dir_meta_bytes = self
            .dir_metas
            .read()
            .as_ref()
            .map_or(0, |v| v.capacity() * std::mem::size_of::<DirMeta>());
        self.dir_arena.heap_bytes()
            + self.dir_str_offsets.heap_bytes()
            + self.dir_sorted_ids.heap_bytes()
            + dir_meta_bytes
            + self.dir_offsets.heap_bytes()
            + self.dir_docs.heap_bytes()
            + self.unique_names.heap_bytes()
            + self.lower_arena.heap_bytes()
            + self.orig_arena.heap_bytes()
            + self.pinyin_arena.heap_bytes()
            + self.entries.heap_bytes()
            + self.pinyin_masks.heap_bytes()
            + self.metas.heap_bytes()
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
        self.dir_str_offsets.len().saturating_sub(1)
    }

    #[inline]
    pub fn dir_path(&self, dir_id: u32) -> &str {
        let Some(slice) = dir_slice_checked(&self.dir_arena, &self.dir_str_offsets, dir_id) else {
            return "";
        };
        // 打开时已逐目录校验 UTF-8；安全转换，不构造 unchecked &str。
        std::str::from_utf8(slice).unwrap_or("")
    }

    /// 返回目录 `dir_id` 下的全部 `doc_id` 切片。
    #[inline]
    pub fn docs_in_dir(&self, dir_id: u32) -> &[u32] {
        let d = dir_id as usize;
        let Some(&start) = self.dir_offsets.get(d) else {
            return &[];
        };
        let Some(&end) = self.dir_offsets.get(d + 1) else {
            return &[];
        };
        let (start, end) = (start as usize, end as usize);
        if end < start {
            return &[];
        }
        self.dir_docs.get(start..end).unwrap_or(&[])
    }

    #[inline]
    pub fn name_lower(&self, idx: usize) -> &str {
        self.entries
            .get(idx)
            .map_or("", |e| self.unique_name_lower(e.name_id))
    }

    #[inline]
    pub fn name(&self, idx: usize) -> &str {
        let Some(e) = self.entries.get(idx) else {
            return "";
        };
        if e.orig_off == u32::MAX {
            self.unique_name_lower(e.name_id)
        } else {
            let start = e.orig_off as usize;
            let len = e.name_len as usize;
            let Some(end) = start.checked_add(len) else {
                return "";
            };
            let Some(bytes) = self.orig_arena.get(start..end) else {
                return "";
            };
            // 打开时已逐条校验 UTF-8；安全转换，不构造 unchecked &str。
            std::str::from_utf8(bytes).unwrap_or("")
        }
    }

    #[inline]
    pub fn kind(&self, idx: usize) -> u32 {
        self.entries.get(idx).map_or(0, |e| u32::from(e.kind))
    }

    /// 按需拼装完整路径。只用于最终入选的 ≤ 200 条搜索命中与快照落盘。
    pub fn full_path(&self, idx: usize) -> String {
        let Some(e) = self.entries.get(idx) else {
            return String::new();
        };
        join_dir_name(self.dir_path(e.parent_id), self.name(idx))
    }

    /// 零分配比较两条记录的完整路径字典序（用于排序 tie-breaker）。
    #[inline]
    pub fn compare_path(&self, a: usize, b: usize) -> CmpOrdering {
        let Some(ea) = self.entries.get(a) else {
            return CmpOrdering::Equal;
        };
        let Some(eb) = self.entries.get(b) else {
            return CmpOrdering::Equal;
        };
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

    /// 按目录路径查找 `dir_id`（在有序 `dir_sorted_ids` 上二分查找，省去整个目录 HashMap）。
    #[inline]
    pub fn dir_id_of(&self, dir_path: &str) -> Option<u32> {
        let needle = dir_path.as_bytes();
        self.dir_sorted_ids
            .binary_search_by(|&id| {
                dir_slice_checked(&self.dir_arena, &self.dir_str_offsets, id)
                    .unwrap_or(&[])
                    .cmp(needle)
            })
            .ok()
            .map(|pos| self.dir_sorted_ids[pos])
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
        let (size, mtime) = self.metas.load(idx);
        Some((self.entries.get(idx)?.kind, size, mtime))
    }
}

/// 批量构建 `IndexStore`：全程零单条堆分配，结束时 O(N) 建出 CSR 目录索引。
pub struct IndexBuilder {
    dirs: Vec<Arc<str>>,
    dir_metas: Vec<(i64, i64)>,
    dir_by_path: FxHashMap<Arc<str>, u32>,
    unique_names: Vec<UniqueName>,
    pinyin_masks: Vec<u32>,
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
    /// 单目录级轻量防重表：仅缓存当前正在写入的 `cur_seen_dir`，切目录即清空（~KB 级，替代原 ~38MB 全盘哈希表）；
    /// 极少数跨目录交错重复（如 `graft_old_subtree`）在 `finish()` 排序 CSR 时零开销兜底去重。
    cur_seen_dir: u32,
    cur_seen: FxHashMap<u64, u32>,
    cur_seen_overflow: FxHashMap<u64, Vec<u32>>,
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
            pinyin_masks: Vec::with_capacity(est_unique),
            lower_arena: Vec::with_capacity(est_unique * 20),
            orig_arena: Vec::with_capacity(est_entries * 4),
            pinyin_arena: Vec::with_capacity(est_unique * 8),
            name_by_hash: FxHashMap::with_capacity_and_hasher(est_unique, Default::default()),
            name_overflow: FxHashMap::default(),
            first_orig_off: Vec::with_capacity(est_unique),
            lower_scratch: Vec::with_capacity(256),
            entries: Vec::with_capacity(est_entries),
            metas: Vec::with_capacity(est_entries),
            cur_seen_dir: u32::MAX,
            cur_seen: FxHashMap::default(),
            cur_seen_overflow: FxHashMap::default(),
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
        // 安全转换：调用方只传合法 UTF-8（ASCII 小写化保持 UTF-8 合法性）。
        let Ok(lower_str) = std::str::from_utf8(lower_bytes) else {
            return None;
        };
        if self.lower_arena.len() + lower_bytes.len() > u32::MAX as usize {
            return None;
        }
        let lower_off = self.lower_arena.len() as u32;
        self.lower_arena.extend_from_slice(lower_bytes);
        let mask = char_mask(lower_str);

        let (pinyin_off, pinyin_mask) = if (mask & MASK_NON_ASCII) != 0 && crate::pinyin::has_han(lower_str) {
            // 每个拼写块：`[count:u8]([len:u16][text bytes][boundary bitmap])*`（V6 掩码独立存放于 `pinyin_masks`）。
            let spellings: Vec<crate::pinyin::OwnedSpelling> =
                crate::pinyin::spellings_owned(lower_str)
                    .into_iter()
                    .filter(|sp| {
                        sp.text.len() <= u16::MAX as usize
                            && sp.boundaries.len()
                                == crate::pinyin::boundary_bitmap_len(sp.text.len())
                    })
                    .collect();
            if spellings.is_empty() {
                (u32::MAX, 0)
            } else {
                let needed = 1usize
                    + spellings
                        .iter()
                        .map(|sp| 2 + sp.text.len() + sp.boundaries.len())
                        .sum::<usize>();
                if self
                    .pinyin_arena
                    .len()
                    .checked_add(needed)
                    .map_or(true, |n| n > u32::MAX as usize)
                    || spellings.len() > u8::MAX as usize
                {
                    (u32::MAX, 0)
                } else {
                    let mut py_mask = 0u32;
                    for sp in &spellings {
                        py_mask |= char_mask(&sp.text);
                    }
                    let off = self.pinyin_arena.len() as u32;
                    self.pinyin_arena.push(spellings.len() as u8);
                    for sp in &spellings {
                        let len = sp.text.len() as u16;
                        self.pinyin_arena.extend_from_slice(&len.to_le_bytes());
                        self.pinyin_arena.extend_from_slice(sp.text.as_bytes());
                        self.pinyin_arena.extend_from_slice(&sp.boundaries);
                    }
                    (off, py_mask)
                }
            }
        } else {
            (u32::MAX, 0)
        };

        let id = self.unique_names.len() as u32;
        self.unique_names.push(UniqueName {
            lower_off,
            char_mask: mask,
            pinyin_off,
            name_len: lower_bytes.len() as u16,
            _pad: 0,
        });
        self.pinyin_masks.push(pinyin_mask);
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
        // 单目录快速防重：切目录即清空，内存恒定在当前单目录规模（KB 级）。
        if self.cur_seen_dir != parent_id {
            self.cur_seen.clear();
            self.cur_seen_overflow.clear();
            self.cur_seen_dir = parent_id;
        }
        let h = hash_bytes(name.as_bytes());
        let collided_first = if let Some(&first_id) = self.cur_seen.get(&h) {
            let e = &self.entries[first_id as usize];
            if e.name_len as usize == name.len()
                && entry_name_slice(e, &self.unique_names, &self.lower_arena, &self.orig_arena)
                    == name.as_bytes()
            {
                return false;
            }
            if let Some(bucket) = self.cur_seen_overflow.get(&h) {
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
            self.cur_seen_overflow.entry(h).or_default().push(doc_id);
        } else {
            self.cur_seen.insert(h, doc_id);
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
        drop(self.cur_seen);
        drop(self.cur_seen_overflow);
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

        // 按文件名对每个目录切片排序（同名按 doc_id 升序保先入优先），并顺带检测极少数跨批重复条目。
        let mut has_cross_dups = false;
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
                    sa.cmp(sb).then_with(|| a.cmp(&b))
                });
                if !has_cross_dups {
                    for w in dir_docs[start..end].windows(2) {
                        let sa = entry_name_slice(
                            &entries[w[0] as usize],
                            unique_names,
                            lower_arena,
                            orig_arena,
                        );
                        let sb = entry_name_slice(
                            &entries[w[1] as usize],
                            unique_names,
                            lower_arena,
                            orig_arena,
                        );
                        if sa == sb {
                            has_cross_dups = true;
                            break;
                        }
                    }
                }
            }
        }

        // 兜底：若存在跨目录交错写入产生的极少数重复（如异常子树 graft），紧凑剔除并重排 CSR。
        if has_cross_dups {
            let mut keep = vec![false; entry_count];
            for d in 0..dir_count {
                let start = dir_offsets[d] as usize;
                let end = dir_offsets[d + 1] as usize;
                let mut prev_name: Option<&[u8]> = None;
                for &doc_id in &dir_docs[start..end] {
                    let name = entry_name_slice(
                        &self.entries[doc_id as usize],
                        &self.unique_names,
                        &self.lower_arena,
                        &self.orig_arena,
                    );
                    if prev_name != Some(name) {
                        keep[doc_id as usize] = true;
                        prev_name = Some(name);
                    }
                }
            }
            let mut remap = vec![u32::MAX; entry_count];
            let mut new_entries = Vec::with_capacity(entry_count);
            let mut new_metas = Vec::with_capacity(entry_count);
            for (old_id, (e, m)) in self
                .entries
                .into_iter()
                .zip(self.metas.into_iter())
                .enumerate()
            {
                if keep[old_id] {
                    remap[old_id] = new_entries.len() as u32;
                    new_entries.push(e);
                    new_metas.push(m);
                }
            }
            self.entries = new_entries;
            self.metas = new_metas;
            let mut new_dir_docs = Vec::with_capacity(self.entries.len());
            let mut new_dir_offsets = Vec::with_capacity(dir_count + 1);
            new_dir_offsets.push(0);
            for d in 0..dir_count {
                let start = dir_offsets[d] as usize;
                let end = dir_offsets[d + 1] as usize;
                for &old_id in &dir_docs[start..end] {
                    let nid = remap[old_id as usize];
                    if nid != u32::MAX {
                        new_dir_docs.push(nid);
                    }
                }
                new_dir_offsets.push(new_dir_docs.len() as u32);
            }
            dir_docs = new_dir_docs;
            dir_offsets = new_dir_offsets;
        }

        if self.dropped_overlong > 0 {
            crate::log_warn!(
                "index builder dropped {} entries with name > 65535 bytes",
                self.dropped_overlong
            );
        }

        // 将临时 `Vec<Arc<str>>` 目录表压平为连续 `dir_arena` + `dir_str_offsets`，并释放 `dir_by_path`。
        let total_dir_bytes: usize = self.dirs.iter().map(|d| d.len()).sum();
        let mut dir_arena = Vec::with_capacity(total_dir_bytes);
        let mut dir_str_offsets = Vec::with_capacity(self.dirs.len() + 1);
        dir_str_offsets.push(0);
        for d in &self.dirs {
            dir_arena.extend_from_slice(d.as_bytes());
            dir_str_offsets.push(dir_arena.len() as u32);
        }
        drop(self.dirs);
        drop(self.dir_by_path);

        dir_arena.shrink_to_fit();
        dir_str_offsets.shrink_to_fit();
        let dir_sorted_ids = build_dir_sorted_ids(&dir_arena, &dir_str_offsets);

        let mut dir_offsets = dir_offsets;
        let mut dir_docs = dir_docs;
        dir_offsets.shrink_to_fit();
        dir_docs.shrink_to_fit();
        self.unique_names.shrink_to_fit();
        self.pinyin_masks.shrink_to_fit();
        self.lower_arena.shrink_to_fit();
        self.orig_arena.shrink_to_fit();
        self.pinyin_arena.shrink_to_fit();
        self.entries.shrink_to_fit();
        self.metas.shrink_to_fit();

        let mut dir_metas: Vec<DirMeta> = self
            .dir_metas
            .into_iter()
            .map(|(m, c)| DirMeta::new(m, c))
            .collect();
        dir_metas.shrink_to_fit();

        IndexStore {
            mmap_guard: None,
            ro_id: 0,
            dir_arena: RoBytes::from_vec(dir_arena),
            dir_str_offsets: RoSlice::from_vec(dir_str_offsets),
            dir_sorted_ids: RoSlice::from_vec(dir_sorted_ids),
            dir_metas: Arc::new(RwLock::new(Some(Arc::new(dir_metas)))),
            saved_at_sec: 0,
            config_matches_snapshot: false,
            dir_offsets: RoSlice::from_vec(dir_offsets),
            dir_docs: RoSlice::from_vec(dir_docs),
            unique_names: RoSlice::from_vec(self.unique_names),
            lower_arena: RoBytes::from_vec(self.lower_arena),
            orig_arena: RoBytes::from_vec(self.orig_arena),
            pinyin_arena: RoBytes::from_vec(self.pinyin_arena),
            entries: RoSlice::from_vec(self.entries),
            pinyin_masks: RoSlice::from_vec(self.pinyin_masks),
            metas: Arc::new(MetaStore::from_mutable(self.metas)),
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
        assert_eq!(store.metas.load(idx), (10, 20));

        let idx2 = store.find_by_path("/a/b/lower.txt").unwrap();
        assert_eq!(store.entries[idx2].orig_off, u32::MAX, "纯小写共享 arena");
        assert_eq!(store.name(idx2), "lower.txt");

        // 跨目录交错重复路径：finish() 必须无遗漏去重且保留先入条目的元数据
        let mut b2 = IndexBuilder::with_capacity(4);
        assert!(b2.push_path("/a/x.txt", 1, 111, 222));
        assert!(b2.push_path("/b/y.txt", 1, 333, 444));
        let _ = b2.push_path("/a/x.txt", 1, 999, 888);
        let store2 = b2.finish();
        assert_eq!(store2.len(), 2);
        let ix = store2.find_by_path("/a/x.txt").unwrap();
        assert_eq!(store2.metas.load(ix), (111, 222));
    }

    #[test]
    fn unique_name_spellings_carry_all_readings_and_syllable_boundaries() {
        let mut b = IndexBuilder::with_capacity(2);
        assert!(b.push_path("/d/着陆.txt", 1, 10, 20));
        let store = b.finish();
        let name_id = store.entries[0].name_id;
        let spellings: Vec<(String, bool, bool)> = store
            .unique_name_spellings(name_id)
            .map(|sp| {
                (
                    sp.text.to_string(),
                    sp.is_boundary(0),
                    sp.is_boundary(sp.text.len()),
                )
            })
            .collect();
        assert!(
            spellings.iter().any(|(text, _, _)| text == "zhuolu.txt"),
            "第三读音 zhuolu 必须写入 pinyin_arena: {spellings:?}"
        );
        assert!(
            spellings.iter().all(|(_, starts, ends)| *starts && *ends),
            "每个拼写都必须带起点/终点音节边界位图"
        );
        // 纯 ASCII 名没有拼音块，迭代器为空。
        let mut b2 = IndexBuilder::with_capacity(1);
        assert!(b2.push_path("/d/plain.txt", 1, 10, 20));
        let s2 = b2.finish();
        assert_eq!(s2.unique_name_spellings(s2.entries[0].name_id).count(), 0);
    }
}
