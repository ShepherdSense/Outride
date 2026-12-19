/// Flip-up auto-activation detector for the EUD phone camera
/// (Dec 15 2026, Jeremy's direction): cameras activate by
/// operator tap OR automatically when the phone is flipped up
/// (chest-mount flip: stowed face-in/down -> raised to view).
///
/// Pure Dart, no sensors_plus here — the controller feeds
/// accelerometer samples (m/s^2, gravity included, device axes:
/// x right, y up the screen, z out of the screen) and this
/// decides. Rules:
/// * A flip is a TRANSITION: stowed sustained, then raised
///   sustained. Already-raised at arm time never fires — the
///   operator must stow then flip, so arming never surprises.
/// * Debounced both ends; shake/motion (magnitude far from
///   1 g) resets the candidate, never fires.
/// * Cooldown after firing so bounce at the hinge can't
///   retrigger.
/// * Symmetric stow event so an auto-started camera stops when
///   flipped back down (controller decides; operator-started
///   cameras are not auto-stopped).
library;

import 'dart:math' as math;

enum FlipEvent { flippedUp, stowed }

class FlipUpDetector {
  FlipUpDetector({
    this.stowSustain = const Duration(milliseconds: 500),
    this.raiseSustain = const Duration(milliseconds: 600),
    this.stowStopSustain = const Duration(milliseconds: 1500),
    this.cooldown = const Duration(seconds: 10),
  });

  final Duration stowSustain;
  final Duration raiseSustain;
  final Duration stowStopSustain;
  final Duration cooldown;

  bool _wasStowed = false;
  bool _raised = false;
  DateTime? _stowSince;
  DateTime? _raiseSince;
  DateTime? _lastFiredAt;
  DateTime? _stowedAt;

  bool get raised => _raised;
  bool get wasStowed => _wasStowed;

  void reset() {
    _wasStowed = false;
    _raised = false;
    _stowSince = null;
    _raiseSince = null;
    _lastFiredAt = null;
    _stowedAt = null;
  }

  /// Stowed: screen facing in/down — gravity reaction points
  /// into the screen (z strongly negative).
  static bool isStowedPose(double x, double y, double z) =>
      z < -6.0 && _nearOneG(x, y, z);

  /// Raised to view: upright portrait, gravity along +y,
  /// screen roughly vertical (|z| small).
  static bool isRaisedPose(double x, double y, double z) =>
      y > 6.5 && z.abs() < 5.0 && _nearOneG(x, y, z);

  static bool _nearOneG(double x, double y, double z) {
    final m = math.sqrt(x * x + y * y + z * z);
    return m > 7.0 && m < 13.0; // reject shake / free-fall
  }

  /// Feed one sample. Returns an event on the sample that
  /// completes a debounced transition, else null.
  FlipEvent? onSample(double x, double y, double z, DateTime at) {
    if (isStowedPose(x, y, z)) {
      _raiseSince = null;
      _stowSince ??= at;
      final held = at.difference(_stowSince!);
      if (!_wasStowed && held >= stowSustain) {
        _wasStowed = true;
        _stowedAt = at;
      }
      if (_raised && held >= stowStopSustain) {
        _raised = false;
        return FlipEvent.stowed;
      }
      return null;
    }
    if (isRaisedPose(x, y, z)) {
      _stowSince = null;
      if (_stowedAt != null &&
          at.difference(_stowedAt!) > const Duration(seconds: 10) &&
          _raiseSince == null) {
        _wasStowed = false;
        _stowedAt = null;
      }
      if (!_wasStowed || _raised) {
        _raiseSince = null;
        return null;
      }
      _raiseSince ??= at;
      if (at.difference(_raiseSince!) < raiseSustain) return null;
      if (_lastFiredAt != null &&
          at.difference(_lastFiredAt!) < cooldown) {
        _wasStowed = false; // suppress, don't delay-fire
        _raiseSince = null;
        return null;
      }
      _raised = true;
      _wasStowed = false;
      _raiseSince = null;
      _lastFiredAt = at;
      return FlipEvent.flippedUp;
    }
    // Neither pose: candidates reset; stowed memory expires
    // after 10 s so pocket/table carry can't arm a later raise.
    _raiseSince = null;
    _stowSince = null;
    if (_stowedAt != null &&
        at.difference(_stowedAt!) > const Duration(seconds: 10)) {
      _wasStowed = false;
      _stowedAt = null;
    }
    return null;
  }
}
