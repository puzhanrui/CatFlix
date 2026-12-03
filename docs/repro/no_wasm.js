// 模拟真机 iOS NodeMobile --no-expose-wasm：WebAssembly 缺失
try { delete globalThis.WebAssembly; } catch (e) { globalThis.WebAssembly = undefined; }
