/** 通过 Picker 持久化授权的目录根（通常是“个人”目录）。 */
export interface AuthorizedRoot {
  uri: string;
  path: string;
  label: string;
}
