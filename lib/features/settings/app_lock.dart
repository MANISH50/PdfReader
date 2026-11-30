import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:local_auth/local_auth.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/providers.dart';
import '../../ui/design_system/design_system.dart';

/// Device authentication (fingerprint, face, device PIN / pattern, Windows
/// Hello). Overridable in tests.
abstract interface class DeviceAuth {
  Future<bool> isAvailable();
  Future<bool> authenticate(String reason);
}

class LocalDeviceAuth implements DeviceAuth {
  final _auth = LocalAuthentication();

  @override
  Future<bool> isAvailable() async {
    try {
      return await _auth.isDeviceSupported();
    } catch (_) {
      return false;
    }
  }

  @override
  Future<bool> authenticate(String reason) async {
    try {
      return await _auth.authenticate(localizedReason: reason, persistAcrossBackgrounding: true);
    } catch (_) {
      return false;
    }
  }
}

final deviceAuthProvider = Provider<DeviceAuth>((ref) => LocalDeviceAuth());

/// Covers the app with a lock screen at start (when [startLocked]) and
/// after it has been in the background for [relockAfter].
class AppLockGate extends ConsumerStatefulWidget {
  const AppLockGate({
    super.key,
    required this.startLocked,
    required this.child,
    this.relockAfter = const Duration(seconds: 30),
  });
  final bool startLocked;
  final Widget child;
  final Duration relockAfter;

  @override
  ConsumerState<AppLockGate> createState() => _AppLockGateState();
}

class _AppLockGateState extends ConsumerState<AppLockGate> with WidgetsBindingObserver {
  late bool _locked = widget.startLocked;
  DateTime? _hiddenAt;
  bool _asking = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_locked) WidgetsBinding.instance.addPostFrameCallback((_) => _unlock());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  bool get _enabled => ref.read(settingsProvider).value?.appLock ?? widget.startLocked;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused) {
      if (!_asking) _hiddenAt ??= DateTime.now();
    } else if (state == AppLifecycleState.resumed) {
      final at = _hiddenAt;
      _hiddenAt = null;
      if (_enabled && !_locked && at != null && DateTime.now().difference(at) >= widget.relockAfter) {
        setState(() => _locked = true);
        unawaited(_unlock());
      }
    }
  }

  Future<void> _unlock() async {
    if (_asking) return;
    _asking = true;
    try {
      final ok = await ref.read(deviceAuthProvider).authenticate('Unlock PdfReader');
      if (ok && mounted) setState(() => _locked = false);
    } finally {
      _asking = false;
      _hiddenAt = null;
    }
  }

  @override
  Widget build(BuildContext context) => Stack(
    fit: StackFit.expand,
    children: [
      ExcludeSemantics(
        excluding: _locked,
        child: TickerMode(enabled: !_locked, child: widget.child),
      ),
      if (_locked)
        Positioned.fill(
          child: Material(
            key: const Key('appLock.screen'),
            child: DecoratedBox(
              decoration: BoxDecoration(gradient: Brand.gradient(Theme.of(context).brightness)),
              child: SafeArea(
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.lock_rounded, size: 72, color: Colors.white),
                      const SizedBox(height: Space.md),
                      const Text(
                        'PdfReader is locked',
                        style: TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: Space.lg),
                      FilledButton.icon(
                        key: const Key('appLock.unlock'),
                        style: FilledButton.styleFrom(
                          backgroundColor: Colors.white,
                          foregroundColor: Brand.gradientColors[1],
                        ),
                        onPressed: _unlock,
                        icon: const Icon(Icons.fingerprint_rounded),
                        label: const Text('Unlock'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
    ],
  );
}

/// Settings switch: turning on requires a successful authentication.
Future<void> toggleAppLock(BuildContext context, WidgetRef ref, bool on) async {
  final auth = ref.read(deviceAuthProvider);
  if (on) {
    if (!await auth.isAvailable()) {
      if (context.mounted) {
        showAppSnackBar(
          context,
          'Set up a screen lock (PIN, fingerprint, face or Windows Hello) on this device first.',
        );
      }
      return;
    }
    if (!await auth.authenticate('Turn on app lock')) return;
  }
  await ref.read(settingsProvider.notifier).change((s) => s.copyWith(appLock: on));
}
