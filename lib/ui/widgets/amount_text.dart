import 'package:material_ui/material_ui.dart';

import '../../core/money/currency.dart';
import '../../core/money/money.dart';
import '../theme/app_colors.dart';

class AmountText extends StatelessWidget {
  const AmountText(
    this.m, {
    super.key,
    this.size = 44,
    this.showDecimals = true,
    this.signed = false,
    this.hero,
    this.decimalSize,
    this.weight = FontWeight.w500,
    this.decoration,
    this.color,
  });

  final Money m;
  final double size;
  final bool showDecimals;
  final bool signed;
  final bool? hero;
  final double? decimalSize;
  final FontWeight weight;
  final TextDecoration? decoration;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors =
        theme.extension<AppColors>() ??
        (theme.brightness == Brightness.dark
            ? AppColors.dark
            : AppColors.light);
    final symbol = currencyOf(m.currency).symbol;
    final formatted = formatMoney(m, signed: signed);
    final symbolStart = formatted.indexOf(symbol);
    final sign = formatted.substring(0, symbolStart);
    final digits = formatted.substring(symbolStart + symbol.length).split('.');
    final decimals = showDecimals && digits.length > 1 ? '.${digits[1]}' : '';

    final style = amountNumberStyle(
      color ?? (m.minor == 0 ? colors.muted : colors.ink),
      size,
      weight: weight,
    ).copyWith(decoration: decoration);
    final small = style.copyWith(fontSize: size / 2);
    final raiseSymbol = hero ?? size >= 24;
    final fullSizeMinus = raiseSymbol && m.isNegative;

    return Semantics(
      label: '$sign$symbol${digits.first}$decimals',
      excludeSemantics: true,
      child: Text.rich(
        TextSpan(
          style: style,
          children: [
            if (fullSizeMinus) TextSpan(text: sign),
            if (raiseSymbol)
              WidgetSpan(
                alignment: PlaceholderAlignment.top,
                child: Text(
                  fullSizeMinus ? symbol : '$sign$symbol',
                  style: small,
                ),
              )
            else
              TextSpan(text: '$sign$symbol'),
            TextSpan(text: digits.first),
            if (decimals.isNotEmpty)
              TextSpan(
                text: decimals,
                style: style.copyWith(
                  color: color ?? colors.muted,
                  fontSize: decimalSize ?? size / 2,
                ),
              ),
          ],
        ),
        textDirection: TextDirection.ltr,
      ),
    );
  }
}

TextStyle amountNumberStyle(
  Color ink,
  double size, {
  FontWeight weight = FontWeight.w500,
}) => TextStyle(
  color: ink,
  fontFamily: 'Bricolage',
  fontSize: size,
  fontWeight: weight,
  fontVariations: [
    const FontVariation('wdth', 80),
    FontVariation('wght', weight.value.toDouble()),
  ],
  fontFeatures: const [FontFeature.tabularFigures()],
);
