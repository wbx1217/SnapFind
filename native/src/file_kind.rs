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
    "doc", "docx", "pdf", "txt", "md", "xls", "xlsx", "ppt", "pptx", "rtf", "odt", "wps", "epub", "mobi",
];
const IMAGE_EXTS: &[&str] = &[
    "jpg", "jpeg", "png", "gif", "bmp", "webp", "svg", "heic", "heif", "tiff", "ico", "raw",
];
const VIDEO_EXTS: &[&str] = &[
    "mp4", "mkv", "avi", "mov", "wmv", "flv", "webm", "m4v", "mpg", "mpeg", "ts", "rmvb",
];
const AUDIO_EXTS: &[&str] = &[
    "mp3", "wav", "flac", "aac", "ogg", "m4a", "wma", "ape", "mid", "midi",
];
const ARCHIVE_EXTS: &[&str] = &[
    "zip", "rar", "7z", "tar", "gz", "bz2", "xz", "iso", "dmg", "tgz",
];
const CODE_EXTS: &[&str] = &[
    "rs", "c", "cc", "cpp", "h", "hpp", "java", "js", "ts", "tsx", "jsx", "py", "go", "rb", "php",
    "html", "css", "scss", "json", "xml", "yaml", "yml", "toml", "sh", "bat", "ps1", "sql", "swift", "kt", "dart",
];

/// 按扩展名归类；目录由调用方直接传 KIND_FOLDER。
pub fn classify(name: &str) -> u32 {
    let lower = name.to_ascii_lowercase();
    let Some((_, ext)) = lower.rsplit_once('.') else {
        return KIND_OTHER;
    };
    if DOCUMENT_EXTS.contains(&ext) {
        KIND_DOCUMENT
    } else if IMAGE_EXTS.contains(&ext) {
        KIND_IMAGE
    } else if VIDEO_EXTS.contains(&ext) {
        KIND_VIDEO
    } else if AUDIO_EXTS.contains(&ext) {
        KIND_AUDIO
    } else if ARCHIVE_EXTS.contains(&ext) {
        KIND_ARCHIVE
    } else if CODE_EXTS.contains(&ext) {
        KIND_CODE
    } else {
        KIND_OTHER
    }
}
