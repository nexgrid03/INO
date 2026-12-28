import 'package:flutter/material.dart';

import '../../l10n/app_localizations.dart';
import '../../models/scan_models.dart';
import '../../theme/app_dimens.dart';
import '../../theme/app_theme.dart';
import '../wallet/wallet_grid.dart' show localizedWalletName;

/// Compact auto-detection summary shown above the editable OCR fields:
/// "Detected as PAN Card · Identity Wallet" with a colour-coded confidence
/// badge. Reassures the user that INO understood the document before they
/// review the details.
class DetectionBadge extends StatelessWidget {
  const DetectionBadge({
    super.key,
    required this.detectedType,
    required this.suggestedWallet,
    required this.confidence,
  });

  final String detectedType;
  final String suggestedWallet;
  final DetectionConfidence confidence;

  @override
  Widget build(BuildContext context) {
    final palette = AppPalette.of(context);
    final l10n = AppLocalizations.of(context);
    return Container(
      padding: const EdgeInsets.all(AppSpacing.md),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            AppColors.primaryGreen.withValues(alpha: 0.10),
            AppColors.lightBlue.withValues(alpha: 0.10),
          ],
        ),
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: AppColors.primaryGreen.withValues(alpha: 0.22)),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final textScale = MediaQuery.textScalerOf(context).scale(14) / 14.0;
          final stackChip = constraints.maxWidth < 330.0 * textScale;
          final details = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text.rich(
                TextSpan(
                  children: [
                    TextSpan(
                      text: '${l10n.t('detectedAs')} ',
                      style: AppText.caption
                          .copyWith(color: palette.textSecondary),
                    ),
                    TextSpan(
                      text: detectedType,
                      style: AppText.subtitle.copyWith(
                        color: palette.textPrimary,
                        fontSize: 13.5,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 2),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(
                      Icons.account_balance_wallet_rounded,
                      size: 13,
                      color: palette.textFaint,
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: Text(
                      localizedWalletName(l10n, suggestedWallet),
                      style: AppText.caption
                          .copyWith(color: palette.textSecondary),
                    ),
                  ),
                ],
              ),
              if (stackChip) ...[
                const SizedBox(height: AppSpacing.xs),
                _ConfidenceChip(confidence: confidence),
              ],
            ],
          );

          return Row(
            crossAxisAlignment:
                stackChip ? CrossAxisAlignment.start : CrossAxisAlignment.center,
            children: [
              Container(
                width: AppSizes.iconContainerSm,
                height: AppSizes.iconContainerSm,
                decoration: BoxDecoration(
                  gradient: AppColors.brandGradient,
                  borderRadius: BorderRadius.circular(AppRadius.chip),
                  boxShadow: [
                    BoxShadow(
                      color: AppColors.primaryGreen.withValues(alpha: 0.30),
                      blurRadius: 12,
                      offset: const Offset(0, 5),
                    ),
                  ],
                ),
                child: const Icon(
                  Icons.auto_awesome_rounded,
                  color: Colors.white,
                  size: 22,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(child: details),
              if (!stackChip) ...[
                const SizedBox(width: AppSpacing.xs),
                _ConfidenceChip(confidence: confidence),
              ],
            ],
          );
        },
      ),
    );
  }
}

class _ConfidenceChip extends StatelessWidget {
  const _ConfidenceChip({required this.confidence});

  final DetectionConfidence confidence;

  @override
  Widget build(BuildContext context) {
    final color = confidence.color;
    final l10n = AppLocalizations.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(AppRadius.pill),
        border: Border.all(color: color.withValues(alpha: 0.28)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 5),
          Flexible(
            child: Text(
              confidence.localizedLabel(l10n),
              style: AppText.label.copyWith(color: color, fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }
}
