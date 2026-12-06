/**
 * 目录页当前没有入参。
 *
 * 但 pushPathByName 的 param 是必填 Object，ArkTS 严格模式下不能传内联对象字面量，
 * 也不接受 null，所以用一个显式类型承接。
 */
export class EmptyNavParam {
}

/** 目录选择页入参：`initialSetup = true` 表示首次授权后进入，此时「保存并返回」默认亮色可直接确认。 */
export class DirectoryNavParam {
  readonly initialSetup: boolean;

  constructor(initialSetup: boolean = false) {
    this.initialSetup = initialSetup;
  }
}
