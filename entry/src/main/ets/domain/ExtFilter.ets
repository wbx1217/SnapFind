/**
 * 后缀过滤的输入归一化（纯函数，可被 node 直接测）。
 *
 * 用户在输入框里可能写：`pdf`、`.pdf`、`PDF`、`*.pdf`、`pdf, jpg`、`pdf jpg`。
 * 这里把它们统一成 `['pdf']` / `['pdf','jpg']` —— 不含点、全小写、去重。
 *
 * 为什么允许 `*.` 和 `.`：用户是从文件管理器看到 `报告.pdf` 才来输入的，
 * 直觉上会带上点或星号。拒绝这些输入等于让用户困惑，而清洗的成本是零。
 *
 * 为什么不做「只允许字母数字」这类强校验：真实扩展名可以含 `-`、`_`、`+`
 * （如 `tar.gz` 里的 `gz`、`c++` 里的 `++`），过度校验会误杀。
 */

/** 分隔符：中英文逗号、分号、空格、竖线都当分隔符 —— 不猜用户习惯哪种。 */
const SEPARATORS: RegExp = /[\s,，;；|]+/;

/**
 * 把用户输入的行内文本切成后缀数组。
 *
 * 空串、纯分隔符、清洗后为空的片段都会被丢弃；结果去重且保序。
 */
export function normalizeExtInput(raw: string): string[] {
  if (raw.length === 0) {
    return [];
  }
  const out: string[] = [];
  for (const piece of raw.split(SEPARATORS)) {
    const cleaned: string = cleanOne(piece);
    if (cleaned.length > 0 && !out.includes(cleaned)) {
      out.push(cleaned);
    }
  }
  return out;
}

/** 清洗单个后缀：去掉 `*.`、`.` 前缀，转小写。 */
function cleanOne(piece: string): string {
  let s: string = piece.trim().toLowerCase();
  // 先剥 `*.`（用户从 glob 习惯带来的），再剥前导点。
  if (s.startsWith('*.')) {
    s = s.substring(2);
  } else if (s.startsWith('*')) {
    s = s.substring(1);
  }
  while (s.startsWith('.')) {
    s = s.substring(1);
  }
  // 尾部残留的点也去掉（`pdf.` 是手误）
  while (s.length > 0 && s.endsWith('.')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/**
 * 后缀列表 → 输入框里回显的文本。
 *
 * 用 `, ` 连接：和用户手输的习惯一致，且回填后再次 normalize 能得到相同结果
 * （幂等），不会出现「打开一次输入框后值就变了」。
 */
export function formatExtInput(exts: string[]): string {
  return exts.join(', ');
}
