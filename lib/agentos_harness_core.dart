/// Platform-neutral Harness contracts and runtime.
///
/// This entrypoint contains the Harness-owned AgentLoop, planning, context,
/// control, event, persistence, and model/tool adapter interfaces. It does
/// not export the Dart VM model, daemon, filesystem, or HTTP implementations.
library;

export 'src/core/core.dart';
