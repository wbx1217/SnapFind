//! 只读零拷贝存储后端（`Owned` 堆向量 / `Mapped` 只读 `mmap` 统一抽象）。
//!
//! 全部 `unsafe` 边界（`libc::mmap` / `munmap` / `madvise` 及 `#[repr(C)]` POD 切片强转）
//! 严格收敛在此单一模块内，通过编译期对齐断言 + 运行期偏移/边界校验守护安全不变量。

use std::fs::File;
use std::io;
use std::ops::Deref;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;

/// 可安全从 8 字节对齐只读字节段零拷贝视图化的定长 POD 类型。
///
/// # Safety
/// 实现类型必须为 `#[repr(C)]`（或内置基本整型）、`Copy`、无内部引用/指针、
/// 任意位模式均合法，且 `align_of::<Self>() <= 8`。
pub unsafe trait Pod: Copy + 'static {}

unsafe impl Pod for u32 {}
unsafe impl Pod for u64 {}

/// 只读 `mmap` 生命周期与延迟清理守卫。
///
/// 当新一代只读索引文件替换旧代时，调用 `mark_delete_on_drop()`：
/// 在途搜索线程仍可安全读完旧映射（绝不触发 `SIGBUS`），待最后一个 `Arc<MmapGuard>`
/// 释放后自动 `munmap` 并从磁盘删除旧文件。
pub struct MmapGuard {
    #[cfg(unix)]
    ptr: *const u8,
    #[cfg(not(unix))]
    buf: Vec<u64>,
    len: usize,
    path: PathBuf,
    delete_on_drop: AtomicBool,
}

// SAFETY: `MmapGuard` 仅持有只读映射地址（Unix）或不可变缓冲区（非 Unix），跨线程共享只读安全。
unsafe impl Send for MmapGuard {}
unsafe impl Sync for MmapGuard {}

impl MmapGuard {
    /// 只读映射磁盘文件。空文件返回 `InvalidData` 错误（V4 文件必含 Header+Trailer）。
    pub fn open(path: PathBuf) -> io::Result<Arc<Self>> {
        let file = File::open(&path)?;
        let len = usize::try_from(file.metadata()?.len())
            .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "file too large"))?;
        if len == 0 {
            return Err(io::Error::new(io::ErrorKind::InvalidData, "empty mmap file"));
        }

        #[cfg(unix)]
        {
            use std::os::unix::io::AsRawFd;
            // SAFETY: 只读私有映射有效文件描述符，`len > 0` 已校验。
            let ptr = unsafe {
                libc::mmap(
                    std::ptr::null_mut(),
                    len,
                    libc::PROT_READ,
                    libc::MAP_PRIVATE,
                    file.as_raw_fd(),
                    0,
                )
            };
            if ptr == libc::MAP_FAILED {
                return Err(io::Error::last_os_error());
            }
            Ok(Arc::new(Self {
                ptr: ptr as *const u8,
                len,
                path,
                delete_on_drop: AtomicBool::new(false),
            }))
        }

        #[cfg(not(unix))]
        {
            // Windows 仅用于宿主机 `cargo test`：读入 8 字节对齐缓冲以保持完全一致的对齐语义。
            use std::io::Read;
            let words = len.div_ceil(8);
            let mut buf = vec![0u64; words];
            let dst = unsafe {
                std::slice::from_raw_parts_mut(buf.as_mut_ptr() as *mut u8, len)
            };
            let mut f = file;
            f.read_exact(dst)?;
            Ok(Arc::new(Self {
                buf,
                len,
                path,
                delete_on_drop: AtomicBool::new(false),
            }))
        }
    }

    #[inline]
    pub fn as_bytes(&self) -> &[u8] {
        #[cfg(unix)]
        {
            // SAFETY: `ptr..ptr+len` 在整个 `MmapGuard` 生命周期内为合法只读映射区。
            unsafe { std::slice::from_raw_parts(self.ptr, self.len) }
        }
        #[cfg(not(unix))]
        {
            // SAFETY: `buf` 长度 `>= len` 且 8 字节对齐。
            unsafe { std::slice::from_raw_parts(self.buf.as_ptr() as *const u8, self.len) }
        }
    }

    /// 标记底层文件在所有只读引用释放后自动删除。
    pub fn mark_delete_on_drop(&self) {
        self.delete_on_drop.store(true, Ordering::Release);
    }

    /// 提示内核立即回收干净只读文件页（后台常驻托盘闲置时压低 RSS）。
    pub fn advise_dontneed(&self) {
        #[cfg(unix)]
        {
            if self.len > 0 {
                // SAFETY: 只读私有映射调用 `MADV_DONTNEED` 仅释放干净页缓存，下次访问透明重读。
                unsafe {
                    libc::madvise(
                        self.ptr as *mut libc::c_void,
                        self.len,
                        libc::MADV_DONTNEED,
                    );
                }
            }
        }
    }
}

impl Drop for MmapGuard {
    fn drop(&mut self) {
        #[cfg(unix)]
        {
            if self.len > 0 && !self.ptr.is_null() {
                // SAFETY: 与 `open` 中的 `libc::mmap` 严格配对。
                unsafe {
                    libc::munmap(self.ptr as *mut libc::c_void, self.len);
                }
            }
        }
        if self.delete_on_drop.load(Ordering::Acquire) {
            let _ = std::fs::remove_file(&self.path);
        }
    }
}

/// 统一只读字节切片（支持 `Owned` 堆字节与 `Mapped` 零拷贝段）。
#[derive(Clone)]
pub enum RoBytes {
    Owned(Vec<u8>),
    Mapped {
        guard: Arc<MmapGuard>,
        start: usize,
        len: usize,
    },
}

impl RoBytes {
    #[inline]
    pub fn empty() -> Self {
        Self::Owned(Vec::new())
    }

    #[inline]
    pub fn from_vec(mut v: Vec<u8>) -> Self {
        v.shrink_to_fit();
        Self::Owned(v)
    }

    pub fn from_mapped(guard: Arc<MmapGuard>, start: usize, len: usize) -> Option<Self> {
        let end = start.checked_add(len)?;
        if end > guard.as_bytes().len() {
            return None;
        }
        Some(Self::Mapped { guard, start, len })
    }

    #[inline]
    pub fn as_slice(&self) -> &[u8] {
        match self {
            Self::Owned(v) => v.as_slice(),
            Self::Mapped { guard, start, len } => &guard.as_bytes()[*start..*start + *len],
        }
    }

    #[cfg(test)]
    #[inline]
    pub fn heap_bytes(&self) -> usize {
        match self {
            Self::Owned(v) => v.capacity(),
            Self::Mapped { .. } => 0,
        }
    }
}

impl Deref for RoBytes {
    type Target = [u8];

    #[inline]
    fn deref(&self) -> &[u8] {
        self.as_slice()
    }
}

/// 统一只读定长 POD 切片（`Deref<Target = [T]>`，对所有现有索引与搜索调用零侵入）。
#[derive(Clone)]
pub enum RoSlice<T: Pod> {
    Owned(Vec<T>),
    Mapped {
        guard: Arc<MmapGuard>,
        start: usize,
        count: usize,
        _marker: std::marker::PhantomData<T>,
    },
}

impl<T: Pod> RoSlice<T> {
    #[inline]
    pub fn empty() -> Self {
        Self::Owned(Vec::new())
    }

    #[inline]
    pub fn from_vec(mut v: Vec<T>) -> Self {
        v.shrink_to_fit();
        Self::Owned(v)
    }

    /// 从 `MmapGuard` 构造零拷贝类型化切片：严格校验偏移对齐、整除性与边界。
    pub fn from_mapped(guard: Arc<MmapGuard>, start: usize, byte_len: usize) -> Option<Self> {
        let elem_size = std::mem::size_of::<T>();
        let elem_align = std::mem::align_of::<T>();
        if elem_size == 0 || elem_align > 8 {
            return None;
        }
        if start % elem_align != 0 || byte_len % elem_size != 0 {
            return None;
        }
        let end = start.checked_add(byte_len)?;
        let bytes = guard.as_bytes();
        if end > bytes.len() {
            return None;
        }
        // 校验真实基址对齐（Unix mmap 页对齐 4096B，Windows Vec<u64> 8B 对齐）
        let ptr = unsafe { bytes.as_ptr().add(start) };
        if (ptr as usize) % elem_align != 0 {
            return None;
        }
        Some(Self::Mapped {
            guard,
            start,
            count: byte_len / elem_size,
            _marker: std::marker::PhantomData,
        })
    }

    #[inline]
    pub fn as_slice(&self) -> &[T] {
        match self {
            Self::Owned(v) => v.as_slice(),
            Self::Mapped {
                guard,
                start,
                count,
                ..
            } => {
                if *count == 0 {
                    return &[];
                }
                let bytes = guard.as_bytes();
                // SAFETY: `from_mapped` 已保证 `ptr` 对齐、`start + count * size_of::<T>() <= bytes.len()`，
                // 且 `T: Pod` 保证任意位模式合法、`guard` 生命周期覆盖整个借用期。
                unsafe {
                    let ptr = bytes.as_ptr().add(*start) as *const T;
                    std::slice::from_raw_parts(ptr, *count)
                }
            }
        }
    }

    #[cfg(test)]
    #[inline]
    pub fn heap_bytes(&self) -> usize {
        match self {
            Self::Owned(v) => v.capacity() * std::mem::size_of::<T>(),
            Self::Mapped { .. } => 0,
        }
    }
}

impl<T: Pod> Deref for RoSlice<T> {
    type Target = [T];

    #[inline]
    fn deref(&self) -> &[T] {
        self.as_slice()
    }
}

/// 将任意 `&[T]` POD 切片转为只读字节视图（供 V4 写盘零拷贝落盘）。
#[inline]
pub fn pod_slice_as_bytes<T: Pod>(slice: &[T]) -> &[u8] {
    if slice.is_empty() {
        return &[];
    }
    let byte_len = slice.len() * std::mem::size_of::<T>();
    // SAFETY: `T: Pod` 为定长 `#[repr(C)]` 无未初始化填充（结构体含显式 `_pad: 0`）。
    unsafe { std::slice::from_raw_parts(slice.as_ptr() as *const u8, byte_len) }
}
