/// Native aggregate entrypoint for the Harness runtime.
///
/// This exports the Core runtime and the native model, tool, filesystem, and
/// logging adapters. Applications with a narrower dependency boundary can
/// import `agentos_harness_core.dart`, `agentos_harness_server.dart`, or
/// `agentos_harness_client.dart` directly.
library;

export 'agentos_harness_native.dart';
