/// HTTP/SSE edge for hosting a Harness engine.
///
/// The server is an adapter around the core engine. It does not construct a
/// model or OpenTool daemon implicitly; the hosting application composes the
/// engine with the native adapters it needs. Import `agentos_harness_core.dart`
/// or `agentos_harness_native.dart` separately for those types.
library;

export 'src/server/server.dart';
