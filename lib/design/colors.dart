import 'dart:ui';

abstract final class UpgradeColors {
  static const backgroundPrimary = Color(0xFF08090B);
  static const backgroundSecondary = Color(0xFF0B0D10);

  static const surfacePrimary = Color(0xFF111317);
  static const surfaceSecondary = Color(0xFF15181C);

  static const borderSubtle = Color(0xFF252A31);
  static const borderNormal = Color(0xFF2E343C);

  static const textPrimary = Color(0xFFE8E8E3);
  static const textSecondary = Color(0xFF9A9FA6);
  static const textMuted = Color(0xFF9299A2);
  static const textDisabled = Color(0xFF50555C);

  static const accent = Color(0xFFB7FF2A);
  static const accentMuted = Color(0xFFA7D91E);

  static const warning = Color(0xFFD6A34B);
  static const warningMuted = Color(0xFF9C7739);
  static const danger = Color(0xFFB84A4A);

  static const markInk = Color(0xFFFF3B30);
}

abstract final class SyntaxColors {
  static const keyword = Color(0xFF9E8CD0);
  static const type = Color(0xFF6FB3A8);
  static const string = Color(0xFFC49A5E);
  static const number = Color(0xFF8AA9C4);
  static const comment = Color(0xFF5B6470);
  static const annotation = Color(0xFF8A93B8);
}

Color? agentBrandColor(String agent) => switch (agent) {
  'codex' => Color(0xFF10A37F),
  'claude' => Color(0xFFD97757),
  _ => null,
};

/// Burned into a cut photo, which leaves the app and so ignores the theme.
const photoMarkInk = UpgradeColors.markInk;
