use rustc_hash::FxHashMap;
use std::sync::OnceLock;

pub const KIND_ALL: u32 = 0xFFFF_FFFF;
pub const KIND_DOCUMENT: u32 = 1 << 0;
pub const KIND_IMAGE: u32 = 1 << 1;
pub const KIND_VIDEO: u32 = 1 << 2;
pub const KIND_AUDIO: u32 = 1 << 3;
pub const KIND_ARCHIVE: u32 = 1 << 4;
pub const KIND_CODE: u32 = 1 << 5;
pub const KIND_FOLDER: u32 = 1 << 6;
pub const KIND_OTHER: u32 = 1 << 7;

const DOCUMENT_EXTS: &[&str] = &[
    "doc", "docx", "pdf", "txt", "md", "xls", "xlsx", "ppt", "pptx", "rtf", "odt", "wps", "epub",
    "mobi", "csv", "log",
];
const IMAGE_EXTS: &[&str] = &[
    "jpg", "jpeg", "png", "gif", "bmp", "webp", "svg", "heic", "heif", "tiff", "ico", "raw",
];
const VIDEO_EXTS: &[&str] = &[
    "mp4", "mkv", "avi", "mov", "wmv", "flv", "webm", "m4v", "mpg", "mpeg", "rmvb",
];
const AUDIO_EXTS: &[&str] = &[
    "mp3", "wav", "flac", "aac", "ogg", "m4a", "wma", "ape", "mid", "midi",
];
const ARCHIVE_EXTS: &[&str] = &[
    "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "iso", "dmg", "tgz",
];
const CODE_EXTS: &[&str] = &[
    "rs", "c", "cc", "cpp", "h", "hpp", "java", "js", "ts", "tsx", "jsx", "ets", "vue", "svelte",
    "py", "go", "rb", "php", "html", "css", "scss", "json", "xml", "yaml", "yml", "toml", "sh",
    "bat", "ps1", "sql", "swift", "kt", "dart",
];

/// 扩展名 → 类型位的表，只构建一次。原来每个文件都要低整名 + 线性扫 6 张表（约 90 次比较），
/// 现在按 `&str` 直接哈希查表，O(1) 且零分配。
static EXT_TABLE: OnceLock<FxHashMap<&'static str, u32>> = OnceLock::new();

fn ext_table() -> &'static FxHashMap<&'static str, u32> {
    EXT_TABLE.get_or_init(|| {
        let mut table = FxHashMap::default();
        for (exts, kind) in [
            (DOCUMENT_EXTS, KIND_DOCUMENT),
            (IMAGE_EXTS, KIND_IMAGE),
            (VIDEO_EXTS, KIND_VIDEO),
            (AUDIO_EXTS, KIND_AUDIO),
            (ARCHIVE_EXTS, KIND_ARCHIVE),
            (CODE_EXTS, KIND_CODE),
        ] {
            for ext in exts {
                table.insert(*ext, kind);
            }
        }
        table
    })
}

/// 按扩展名归类；目录由调用方直接传 KIND_FOLDER。
///
/// 入参必须是**已 ASCII 小写化**的文件名：`scanner::to_entry` 已经为搜索算过
/// `name_lower`，这里直接复用，避免每个文件多一次 String 分配与 lowercase。
pub fn classify_lower(lower_name: &str) -> u32 {
    let Some((stem, ext)) = lower_name.rsplit_once('.') else {
        return KIND_OTHER;
    };
    // 隐藏文件（如 `.bashrc`、`.gitignore`）点号在首位，不算扩展名。
    if stem.is_empty() || ext.is_empty() {
        return KIND_OTHER;
    }
    ext_table().get(ext).copied().unwrap_or(KIND_OTHER)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn classifies_common_extensions() {
        assert_eq!(classify_lower("report.pdf"), KIND_DOCUMENT);
        assert_eq!(classify_lower("photo.png"), KIND_IMAGE);
        assert_eq!(classify_lower("main.rs"), KIND_CODE);
        assert_eq!(classify_lower("archive.tar.gz"), KIND_ARCHIVE);
    }

    #[test]
    fn upper_case_input_is_not_matched() {
        // 契约：调用方负责小写化。这里明确固定行为，避免有人误传原始文件名。
        assert_eq!(classify_lower("REPORT.PDF"), KIND_OTHER);
    }

    #[test]
    fn unknown_extension_is_other() {
        assert_eq!(classify_lower("file.unknown"), KIND_OTHER);
        assert_eq!(classify_lower("README"), KIND_OTHER);
        assert_eq!(classify_lower(".bashrc"), KIND_OTHER);
        assert_eq!(classify_lower(".pdf"), KIND_OTHER);
        assert_eq!(classify_lower("index.ets"), KIND_CODE);
        assert_eq!(classify_lower("data.csv"), KIND_DOCUMENT);
    }

    #[test]
    fn no_duplicate_extensions_across_categories() {
        let mut seen = FxHashMap::default();
        for (exts, kind) in [
            (DOCUMENT_EXTS, KIND_DOCUMENT),
            (IMAGE_EXTS, KIND_IMAGE),
            (VIDEO_EXTS, KIND_VIDEO),
            (AUDIO_EXTS, KIND_AUDIO),
            (ARCHIVE_EXTS, KIND_ARCHIVE),
            (CODE_EXTS, KIND_CODE),
        ] {
            for ext in exts {
                assert!(
                    seen.insert(*ext, kind).is_none(),
                    "duplicate extension `{ext}` across categories"
                );
            }
        }
    }
}
