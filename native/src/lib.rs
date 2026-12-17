#![cfg_attr(test, allow(dead_code))]

mod blacklist;
mod engine;
mod file_kind;
mod frecency;
mod fuzzy;
mod hydrate;
mod index;
mod logging;
mod model;
mod napi_api;
mod overlay;
mod pinyin;
mod query;
mod query_parser;
mod rank;
mod ro_store;
mod scanner;
mod snapshot;
// 基准只在测试二进制里存在：`cargo test` 时参与编译，release .so 里一行都不进。
// 不加这个门控的话，20 个 bench 函数与 statx FFI 会被编进产物并在每次构建时
// 报 20 条 dead_code 警告。
#[cfg(test)]
mod statbench;
mod text;
mod treemap;
mod tree;
