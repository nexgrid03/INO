import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../../models/dashboard_models.dart';
import '../../services/biometric_service.dart';
import '../../theme/app_dimens.dart';
import '../../theme/app_theme.dart';
import '../../theme/theme_style.dart';
import '../common/ino_svg_icon.dart';
import '../common/liquid_glass.dart';
import '../dashboard/fade_slide_in.dart';
import '../pressable_scale.dart';
import '../security/biometric_ux.dart';
import 'launcher_glass_icon_tile.dart';

/// The Home hero block, replicating the reference vault layout:
///
///   1. A luminous glass hero card - digital-identity illustration on the left,
///      an eyebrow / headline / subtitle column with a gradient CTA on the
///      right ("Your Vault is … / View Documents →").
///   2. A strip of four compact summary tiles beneath it (label on top, big
///      count + icon chip below) - the reference "Reminders" tile alignment.
///
/// All counts and tap targets are the same as before; only the arrangement
/// changed.
class DashboardCard extends StatefulWidget {
  const DashboardCard({
    super.key,
    required this.hero,
    this.documentsExpiring = 0,
    this.remindersToday = 0,
    this.insuranceRenewals = 0,
    this.emiDue = 0,
    this.pendingCount = 0,
    this.showSummaryStrip = true,
    this.replaceRemindersWithPending = false,
    this.onDocumentsExpiring,
    this.onEmiDues,
    this.onRemindersToday,
    this.onInsuranceRenewals,
    this.onPending,
    this.onCta,
    this.onAssets,
    this.onProtected,
  });

  final HomeHero hero;

  // Real counts for the four summary tiles - 0 when there's nothing to show.
  final int documentsExpiring;
  final int remindersToday;
  final int insuranceRenewals;
  final int emiDue;
  final int pendingCount;

  /// When false, only the vault hero card is shown.
  final bool showSummaryStrip;

  /// Launcher theme: third tile is Pending (not Reminders).
  final bool replaceRemindersWithPending;
  final VoidCallback? onDocumentsExpiring;
  final VoidCallback? onEmiDues;
  final VoidCallback? onRemindersToday;
  final VoidCallback? onInsuranceRenewals;
  final VoidCallback? onCta;
  final VoidCallback? onAssets;
  final VoidCallback? onPending;
  final VoidCallback? onProtected;

  @override
  State<DashboardCard> createState() => _DashboardCardState();
}

class _DashboardCardState extends State<DashboardCard>
    with SingleTickerProviderStateMixin {
  // Created in [initState] (never lazily) so [dispose] never looks up
  // TickerMode on a deactivated element when the light/dark hero path differs.
  AnimationController? _ambient;

  @override
  void initState() {
    super.initState();
    _ambient = AnimationController(
      vsync: this,
      duration: const Duration(seconds: 12),
    )..repeat(reverse: true);
  }

  @override
  void dispose() {
    _ambient?.dispose();
    _ambient = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHero(palette),

        if (widget.showSummaryStrip) ...[
          const SizedBox(height: 12),
          HomeSummaryStrip(
            documentsExpiring: widget.documentsExpiring,
            remindersToday: widget.remindersToday,
            insuranceRenewals: widget.insuranceRenewals,
            emiDue: widget.emiDue,
            pendingCount: widget.pendingCount,
            replaceRemindersWithPending: widget.replaceRemindersWithPending,
            enlargedIcons: widget.replaceRemindersWithPending,
            onDocumentsExpiring: widget.onDocumentsExpiring ?? widget.onPending,
            onEmiDues: widget.onEmiDues ?? widget.onCta,
            onRemindersToday: widget.onRemindersToday ?? widget.onCta,
            onInsuranceRenewals:
                widget.onInsuranceRenewals ?? widget.onProtected,
            onPending: widget.onPending,
          ),
        ],
      ],
    );
  }

  /// Vault hero. Launcher + Aqua family + Clay share the 3D vault mock
  /// (copy left, art right on glass). Classic / bold / soft keep the
  /// digital-ID mascot layout.
  Widget _buildHero(AppPalette palette) {
    if (InoStyle.usesDivineGlass(context)) {
      return _ClayVaultHero(onCta: widget.onCta);
    }

    final dark = palette.isDark;
    final l10n = AppLocalizations.of(context);
    final eyebrow = AppColors.primaryGreen;
    final washCore = dark
        ? AppColors.primaryGreen.withValues(alpha: 0.12)
        : AppColors.secondaryGreen.withValues(alpha: 0.28);
    final washMid = dark
        ? AppColors.primaryGreen.withValues(alpha: 0.05)
        : AppColors.skyBlue.withValues(alpha: 0.12);

    return LiquidGlass(
      borderRadius: BorderRadius.circular(AppRadius.large),
      // Opaque frost — BackdropFilter on the hero + tile grid tanks Flutter web.
      enableBlur: false,
      frost: dark ? 1.15 : 0.78,
      shadow: true,
      child: Stack(
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(gradient: palette.cardGradient),
            ),
          ),
          // Soft brand wash behind the shield.
          Positioned(
            left: -24,
            top: -36,
            bottom: -36,
            width: 190,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  colors: [washCore, washMid, Colors.transparent],
                  stops: const [0.0, 0.45, 1.0],
                ),
              ),
            ),
          ),
          // Gentle ambient shift (light only — keeps dark cards calmer).
          // RepaintBoundary keeps the gradient repaint inside its own layer,
          // and quantising t (same trick as InoBackground) means the equal
          // BoxDecoration short-circuits the repaint on most ticks instead of
          // re-rasterising the hero every frame for invisible movement.
          if (!dark && _ambient != null)
            Positioned.fill(
              child: IgnorePointer(
                child: RepaintBoundary(
                  child: AnimatedBuilder(
                    animation: _ambient!,
                    builder: (context, _) {
                      final t =
                          (Curves.easeInOut.transform(_ambient!.value) * 120)
                              .roundToDouble() /
                          120;
                      return DecoratedBox(
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment(-1 + t * 0.3, -1),
                            end: Alignment(1, 1 - t * 0.3),
                            colors: [
                              AppColors.tealFoam.withValues(alpha: 0.20),
                              AppColors.tealMist.withValues(alpha: 0.08),
                              Colors.transparent,
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 18, 16, 18),
            child: LayoutBuilder(
              builder: (context, constraints) {
                // Shrink mascot on narrow phones so headline/CTA stay usable.
                final mascotW = (constraints.maxWidth * 0.38).clamp(
                  100.0,
                  140.0,
                );
                final titleSize = constraints.maxWidth < 280 ? 18.0 : 22.0;
                return IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(
                        width: mascotW,
                        child: const Center(child: _MascotBadge()),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            Text(
                              l10n.t('yourVaultEyebrow'),
                              style: TextStyle(
                                color: eyebrow,
                                fontSize: 11,
                                fontWeight: FontWeight.w800,
                                letterSpacing: 1.4,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              l10n.t('vaultFullyProtected'),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: palette.textPrimary,
                                fontSize: titleSize,
                                fontWeight: FontWeight.w800,
                                letterSpacing: -0.4,
                                height: 1.15,
                              ),
                            ),
                            const SizedBox(height: 6),
                            Text(
                              l10n.t('vaultBackedUpSubtitle'),
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: palette.textSecondary,
                                fontSize: 13,
                                fontWeight: FontWeight.w500,
                                height: 1.35,
                              ),
                            ),
                            const SizedBox(height: 14),
                            _HeroCta(onTap: widget.onCta),
                          ],
                        ),
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

/// Vault hero for Launcher / Aqua / Clay — light glass card with the 3D vault
/// illustration on the left and copy + actions on the right. Shared across
/// Android and iOS, readable in light and dark.
class _ClayVaultHero extends StatelessWidget {
  const _ClayVaultHero({this.onCta});

  final VoidCallback? onCta;

  static const _asset = 'assets/home/hero_vault_clay.png';

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final dark = palette.isDark;
    final l10n = AppLocalizations.of(context);
    final textScale = MediaQuery.textScalerOf(context).scale(1.0);

    return LiquidGlass(
      borderRadius: BorderRadius.circular(AppRadius.large),
      enableBlur: false,
      frost: dark ? 1.15 : 0.88,
      shadow: true,
      child: Stack(
        children: [
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: dark
                    ? palette.cardGradient
                    : LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [
                          Colors.white.withValues(alpha: 0.96),
                          AppColors.secondaryGreen.withValues(alpha: 0.10),
                          Colors.white.withValues(alpha: 0.92),
                        ],
                        stops: const [0.0, 0.55, 1.0],
                      ),
              ),
            ),
          ),
          // Soft teal wash behind the 3D vault illustration (left).
          Positioned(
            left: -28,
            top: -40,
            bottom: -40,
            width: 200,
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: RadialGradient(
                  colors: [
                    AppColors.primaryGreen.withValues(
                      alpha: dark ? 0.18 : 0.14,
                    ),
                    AppColors.skyBlue.withValues(alpha: dark ? 0.08 : 0.08),
                    Colors.transparent,
                  ],
                  stops: const [0.0, 0.4, 1.0],
                ),
              ),
            ),
          ),
          // Top-right protection verification badge.
          Positioned(
            top: 12,
            right: 12,
            child: Icon(
              Icons.verified_user_rounded,
              size: 18,
              color: AppColors.primaryGreen.withValues(alpha: 0.9),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(10, 18, 16, 18),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final maxW = constraints.maxWidth;
                final stackFallback =
                    maxW < 235 || (textScale >= 1.55 && maxW < 310);
                final compact = maxW < 320 || textScale > 1.2;
                final titleSize = maxW < 290
                    ? 16.5
                    : compact
                        ? 18.0
                        : 20.5;
                final artW = stackFallback
                    ? (maxW * 0.52).clamp(108.0, 150.0)
                    : (maxW * (compact ? 0.36 : 0.40)).clamp(92.0, 175.0);
                final gap = compact ? 8.0 : 12.0;

                final art = SizedBox(
                  width: artW,
                  child: Center(
                    child: AspectRatio(
                      aspectRatio: 595 / 570,
                      child: Image.asset(
                        _asset,
                        fit: BoxFit.contain,
                        filterQuality: FilterQuality.high,
                        errorBuilder: (_, _, _) => Icon(
                          Icons.shield_rounded,
                          color: AppColors.primaryGreen,
                          size: 56,
                        ),
                      ),
                    ),
                  ),
                );

                final copy = _copy(
                  palette: palette,
                  titleSize: titleSize,
                  eyebrow: l10n.t('yourVaultEyebrow'),
                  headline: l10n.t('vaultFullyProtected'),
                  subtitle: l10n.t('vaultBackedUpSubtitle'),
                  ctaLabel: l10n.t('viewDocuments'),
                  compact: compact,
                  reserveTopRightBadge: !stackFallback,
                );

                if (stackFallback) {
                  return Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Center(child: art),
                      const SizedBox(height: 12),
                      copy,
                    ],
                  );
                }

                return IntrinsicHeight(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      art,
                      SizedBox(width: gap),
                      Expanded(child: copy),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _copy({
    required AppPalette palette,
    required double titleSize,
    required String eyebrow,
    required String headline,
    required String subtitle,
    required String ctaLabel,
    required bool compact,
    required bool reserveTopRightBadge,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Padding(
          padding: EdgeInsets.only(right: reserveTopRightBadge ? 20 : 0),
          child: Text(
            eyebrow,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: AppColors.primaryGreen,
              fontSize: 11,
              fontWeight: FontWeight.w800,
              letterSpacing: 1.4,
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(
          headline,
          maxLines: compact ? 3 : 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: palette.textPrimary,
            fontSize: titleSize,
            fontWeight: FontWeight.w800,
            letterSpacing: -0.4,
            height: 1.15,
          ),
        ),
        const SizedBox(height: 6),
        Text(
          subtitle,
          maxLines: compact ? 3 : 2,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: palette.textSecondary,
            fontSize: compact ? 12.5 : 13,
            fontWeight: FontWeight.w500,
            height: 1.35,
          ),
        ),
        const SizedBox(height: 14),
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(child: _HeroCta(onTap: onCta, label: ctaLabel)),
            SizedBox(width: compact ? 8 : 10),
            _FingerprintOption(palette: palette),
          ],
        ),
      ],
    );
  }
}

/// Fingerprint biometric option button located at the bottom of the hero card.
class _FingerprintOption extends StatelessWidget {
  const _FingerprintOption({required this.palette});

  final AppPalette palette;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    return ValueListenableBuilder<bool>(
      valueListenable: BiometricService.instance.lockEnabled,
      builder: (context, enabled, _) {
        return Tooltip(
          message: enabled
              ? l10n.t('biometricProtected')
              : l10n.t('enableBiometricLock'),
          child: PressableScale(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () async {
                if (!enabled) {
                  final support = await BiometricService.instance.support();
                  if (support == BiometricSupport.unsupported) {
                    if (context.mounted) {
                      BiometricUx.errorSnack(
                        context,
                        l10n.t('biometricUnsupportedDevice'),
                      );
                    }
                    return;
                  }
                  if (support == BiometricSupport.notEnrolled) {
                    if (context.mounted) {
                      final openSettings =
                          await BiometricUx.noBiometricsDialog(context);
                      if (openSettings) {
                        await BiometricService.instance
                            .openEnrollmentSettings();
                      }
                    }
                    return;
                  }
                  final outcome =
                      await BiometricService.instance.authenticateDetailed(
                    reason: l10n.t('confirmIdentityEnable'),
                  );
                  if (outcome.ok) {
                    await BiometricService.instance.setLockEnabled(true);
                    if (context.mounted) {
                      BiometricUx.successSnack(
                        context,
                        l10n.t('biometricEnabledMsg'),
                      );
                    }
                  }
                } else {
                  if (context.mounted) {
                    BiometricUx.successSnack(
                      context,
                      l10n.t('biometricProtected'),
                    );
                  }
                }
              },
              child: Container(
                height: 38,
                width: 38,
                decoration: BoxDecoration(
                  gradient: AppColors.brandGradient,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                      color: AppColors.primaryGreen.withValues(alpha: 0.35),
                      blurRadius: 12,
                      offset: const Offset(0, 5),
                    ),
                  ],
                ),
                child: const Center(
                  child: Icon(
                    Icons.fingerprint_rounded,
                    size: 21,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// The hero's gradient pill CTA - "View Documents →".
class _HeroCta extends StatelessWidget {
  const _HeroCta({this.onTap, this.label});

  final VoidCallback? onTap;

  /// Pre-resolved label; falls back to the localized "View Documents".
  final String? label;

  @override
  Widget build(BuildContext context) {
    return PressableScale(
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: FittedBox(
          fit: BoxFit.scaleDown,
          alignment: Alignment.centerLeft,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
            decoration: BoxDecoration(
              gradient: AppColors.brandGradient,
              borderRadius: BorderRadius.circular(999),
              boxShadow: [
                BoxShadow(
                  color: AppColors.primaryGreen.withValues(alpha: 0.35),
                  blurRadius: 12,
                  offset: const Offset(0, 5),
                ),
              ],
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  label ?? AppLocalizations.of(context).t('viewDocuments'),
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(width: 6),
                const Icon(
                  Icons.arrow_forward_rounded,
                  size: 15,
                  color: Colors.white,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Hero visual — digital-identity illustration with transparent backdrop
/// so it blends into the aqua / glass hero wash.
class _MascotBadge extends StatelessWidget {
  const _MascotBadge();

  static const _asset = 'assets/home/hero_digital_id.png';

  @override
  Widget build(BuildContext context) {
    return AspectRatio(
      aspectRatio: 601 / 521,
      child: Image.asset(
        _asset,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.high,
        errorBuilder: (_, error, stackTrace) =>
            Icon(Icons.shield_rounded, color: AppColors.primaryGreen, size: 48),
      ),
    );
  }
}

/// The four summary counts as one compact row (Expiring · EMI Due ·
/// Reminders/Pending · Insurance). Used under the hero on Classic, or as a
/// lower section on Launcher.
class HomeSummaryStrip extends StatelessWidget {
  const HomeSummaryStrip({
    super.key,
    required this.documentsExpiring,
    required this.remindersToday,
    required this.insuranceRenewals,
    required this.emiDue,
    this.pendingCount = 0,
    this.replaceRemindersWithPending = false,
    this.enlargedIcons = false,
    this.onDocumentsExpiring,
    this.onEmiDues,
    this.onRemindersToday,
    this.onInsuranceRenewals,
    this.onPending,
  });

  final int documentsExpiring;
  final int remindersToday;
  final int insuranceRenewals;
  final int emiDue;
  final int pendingCount;
  final bool replaceRemindersWithPending;
  final bool enlargedIcons;
  final VoidCallback? onDocumentsExpiring;
  final VoidCallback? onEmiDues;
  final VoidCallback? onRemindersToday;
  final VoidCallback? onInsuranceRenewals;
  final VoidCallback? onPending;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context);
    final use3d = InoStyle.usesHome3dIcons(context);
    final third = replaceRemindersWithPending
        ? (
            label: l10n.t('pending'),
            value: pendingCount,
            icon: Icons.pending_actions_rounded,
            image: use3d ? InoHomeIcons3d.attnPending : null,
            accent: AppColors.accentCoral,
            onTap: onPending ?? onRemindersToday,
          )
        : (
            label: l10n.t('reminders'),
            value: remindersToday,
            icon: Icons.alarm_rounded,
            image: use3d ? InoHomeIcons3d.attnPending : null,
            accent: AppColors.accentCoral,
            onTap: onRemindersToday,
          );

    final tiles =
        <
          ({
            String label,
            int value,
            IconData icon,
            String? image,
            Color accent,
            VoidCallback? onTap,
          })
        >[
          (
            label: l10n.t('expiring'),
            value: documentsExpiring,
            icon: Icons.warning_amber_rounded,
            image: use3d ? InoHomeIcons3d.attnExpiring : null,
            accent: AppColors.warning,
            onTap: onDocumentsExpiring,
          ),
          (
            label: l10n.t('emiDue'),
            value: emiDue,
            icon: Icons.account_balance_wallet_rounded,
            image: use3d ? InoHomeIcons3d.attnEmi : null,
            accent: AppColors.accentBlue,
            onTap: onEmiDues,
          ),
          third,
          (
            label: l10n.t('insurance'),
            value: insuranceRenewals,
            icon: Icons.shield_rounded,
            image: use3d ? InoHomeIcons3d.attnInsurance : null,
            accent: AppColors.vaultIdentity,
            onTap: onInsuranceRenewals,
          ),
        ];

    if (enlargedIcons) {
      // Launcher: same glass as My Vaults — single 4-across row (unchanged layout).
      // Labels stay one line via FittedBox inside LauncherGlassIconTile.
      Widget tile(int i) => LauncherGlassIconTile(
        label: tiles[i].label,
        count: tiles[i].value,
        imageAsset: tiles[i].image,
        icon: tiles[i].image == null ? tiles[i].icon : null,
        accent: tiles[i].accent,
        onTap: tiles[i].onTap ?? () {},
      );
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < tiles.length; i++) ...[
            if (i > 0) const SizedBox(width: 10),
            Expanded(child: tile(i)),
          ],
        ],
      );
    }

    return Row(
      children: [
        for (var i = 0; i < tiles.length; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(
            child: FadeSlideIn(
              delay: Duration(milliseconds: 120 + i * 90),
              offset: 18,
              child: _StripTile(
                label: tiles[i].label,
                value: '${tiles[i].value}',
                icon: tiles[i].icon,
                accent: tiles[i].accent,
                onTap: tiles[i].onTap,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

/// Classic compact summary tile: label + count + tint chip inside glass.
class _StripTile extends StatelessWidget {
  const _StripTile({
    required this.label,
    required this.value,
    required this.icon,
    required this.accent,
    this.onTap,
  });

  final String label;
  final String value;
  final IconData icon;
  final Color accent;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);

    final tile = LiquidGlass(
      borderRadius: BorderRadius.circular(16),
      enableBlur: false,
      blur: 18,
      padding: const EdgeInsets.fromLTRB(10, 9, 9, 9),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(
              label,
              maxLines: 1,
              style: TextStyle(
                color: palette.textSecondary,
                fontSize: 10.5,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          const SizedBox(height: 7),
          Row(
            children: [
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(
                    value,
                    style: TextStyle(
                      color: palette.textPrimary,
                      fontSize: 21,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.5,
                      height: 1,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 6),
              Container(
                width: 26,
                height: 26,
                decoration: BoxDecoration(
                  color: accent.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(8),
                ),
                alignment: Alignment.center,
                child: Icon(icon, color: accent, size: 15),
              ),
            ],
          ),
        ],
      ),
    );

    if (onTap == null) return tile;
    return PressableScale(
      pressedScale: 0.96,
      child: GestureDetector(
        onTap: onTap,
        behavior: HitTestBehavior.opaque,
        child: tile,
      ),
    );
  }
}
