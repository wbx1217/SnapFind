/**
 * 目录页当前没有入参。
 *
 * 但 pushPathByName 的 param 是必填 Object，ArkTS 严格模式下不能传内联对象字面量，
 * 也不接受 null，所以用一个显式类型承接。
 */
export class EmptyNavParam {
}
