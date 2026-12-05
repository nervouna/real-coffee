#[cfg(target_arch = "wasm32")]
mod abi;
mod dispatch;
#[cfg(test)]
mod tests;
mod types;

pub use dispatch::dispatch_json;
